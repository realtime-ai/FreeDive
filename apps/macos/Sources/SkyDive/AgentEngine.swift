import LiveHarness
import AppKit
import CoreImage
import ScreenCaptureKit
import DiveCore

/// Core real-time Computer Use engine inspired by OpenAI Skydive & MiG-NJU/MiniSkydive:
/// - 4 FPS ScreenCaptureKit capture gated by `ChangeGate` (only significant screen changes hit the model)
/// - Concurrent Async Dual-Loop: Foreground System 1 Fast Actor + Background System 2 Slow Planner/Reflector (2-frame visual diff)
/// - Persistent Local Computer Memory recall & recording
/// - Click-through `ScreenOverlay` visual guidance/previews
/// - Safety confirmation pausing and instant human takeover
@MainActor
final class AgentEngine {
    var voiceOccupied = false {
        didSet { if voiceOccupied && !oldValue { speechGeneration &+= 1 } }
    }
    private var speechGeneration = 0
    private func waitForSpeech() async throws {
        while voiceOccupied { try await Task.sleep(for: .milliseconds(25)) }
        try Task.checkCancellation()
    }

    private let overlay: ScreenOverlay
    private let takeover: TakeoverMonitor
    private let input: InputController
    private let memory: ComputerMemory
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let transport = PlannerTransport()
    private let speculativeTransport = PlannerTransport()
    private var speculativeCoordinator = SpeculativePrePlanCoordinator()
    private var speculativeTask: Task<Void, Never>?
    private var speculativeBaselineSamples: [UInt8]?
    private var activeSlowWorker: Task<Void, Never>?

    /// Immediately aborts all in-flight LLM network requests (streaming fast planner, structured
    /// DeepSeek fallback, and background slow reflection) without waiting for the current step
    /// to reach a cooperative cancellation check.
    func cancelInFlightLLM(reason: String = "task_stopped") {
        cancelSpeculativePrePlan(specID: nil, reason: reason)
        activeSlowWorker?.cancel()
        activeSlowWorker = nil
        transport.cancel(reason: reason)
    }

    /// Option A speculative pre-planning: runs read-only capture + AX + Step 1 streaming LLM
    /// in the background while the user finishes speaking. NEVER injects input, activates apps,
    /// or mutates UI state.
    func prepareSpeculativePlan(
        specID: String,
        goal: String,
        apiKey: String?,
        config: EngineConfig,
        priorConversationContext: String? = nil,
        startingThread: ContextThread? = nil
    ) {
        let beginResult = speculativeCoordinator.begin(
            specID: specID,
            goal: goal,
            mode: config.policy.mode
        )
        guard case .accepted(let gen, _) = beginResult else { return }

        speculativeTask?.cancel()
        speculativeTask = nil
        speculativeBaselineSamples = nil
        speculativeTransport.cancel(reason: "superseded")
        warmupConnections()

        // 1. Trivial local OS commands pre-plan in 0ms without screen capture or LLM calls.
        if config.policy.mode == .act, let localAction = LocalCommand.parse(goal) {
            let snapshot = SpeculativePrePlanSnapshot(
                specID: specID,
                goal: goal,
                mode: config.policy.mode,
                targetAppName: "macOS",
                targetWindowTitle: "",
                screenHash: nil,
                preparedAtMs: monotonicMs(),
                payload: .localCommand(localAction)
            )
            _ = speculativeCoordinator.markReady(generation: gen, snapshot: snapshot)
            return
        }

        // 2. Vision + AX pre-planning is strictly Act-mode read-only and requires permissions + API key.
        guard config.policy.mode == .act,
              CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              let apiKey, !apiKey.isEmpty else {
            _ = speculativeCoordinator.cancel(specID: specID, reason: "prereq_missing")
            return
        }

        let logger = RunLogger(fileURL: nil)
        speculativeTask = Task { [weak self] in
            guard let self else { return }
            let prepStartMs = monotonicMs()
            do {
                try Task.checkCancellation()
                let settings = config.capture
                let target = try await WindowLocator.resolveCaptureTarget(
                    scope: settings.captureScope,
                    lastExternalPID: settings.lastExternalPID,
                    goal: goal
                )
                try Task.checkCancellation()

                let fullDisplay = settings.lockedWindowID == nil
                let captureFrame = fullDisplay ? target.display.frame : target.descriptor.frame
                let activeContext = MacCaptureSession.resolveExternalContext(
                    locked: settings.lockedWindowID != nil ? target.descriptor : nil,
                    fallbackPID: target.descriptor.pid,
                    fallbackRect: captureFrame
                )

                // Read-only single screenshot (never opens a long-lived stream or touches overlay/focus).
                let scConfig = SCStreamConfiguration()
                let filter: SCContentFilter
                if !fullDisplay, let window = target.window {
                    scConfig.width = max(1, Int(window.frame.width))
                    scConfig.height = max(1, Int(window.frame.height))
                    scConfig.ignoreShadowsSingleWindow = true
                    filter = SCContentFilter(desktopIndependentWindow: window)
                } else {
                    scConfig.width = max(1, Int(target.display.width))
                    scConfig.height = max(1, Int(target.display.height))
                    let excluded = target.selfApp.map { [$0] } ?? []
                    filter = SCContentFilter(display: target.display, excludingApplications: excluded, exceptingWindows: [])
                }
                scConfig.pixelFormat = kCVPixelFormatType_32BGRA
                scConfig.showsCursor = true
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: scConfig)
                try Task.checkCancellation()

                let samples = ScreenChangeStream.downsampleRGB(cgImage: cgImage)
                let screenHash = ChangeGate.perceptualHash(samples)
                let dummyFrame = CapturedFrame(
                    image: cgImage,
                    revision: 1,
                    metrics: ChangeMetrics(changed: true, ratio: 1.0, maxDelta: 255, screenHash: screenHash),
                    receivedMs: monotonicMs(),
                    stats: CaptureStats()
                )
                let requestedRect: CGRect = {
                    guard fullDisplay, let win = activeContext.activeWindowFrame else { return captureFrame }
                    let displayBox = CropBox(x: captureFrame.origin.x, y: captureFrame.origin.y, width: captureFrame.width, height: captureFrame.height)
                    let windowBox = CropBox(x: win.origin.x, y: win.origin.y, width: win.width, height: win.height)
                    guard let crop = ActiveWindowCrop.compute(display: displayBox, window: windowBox) else {
                        return captureFrame
                    }
                    return CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
                }()
                let (decisionImage, decisionRect) = dummyFrame.cropped(to: requestedRect, displayRect: captureFrame)
                let isCroppedWindow = fullDisplay && decisionRect != captureFrame
                let encodeMaxWidth: CGFloat = isCroppedWindow ? 1024 : 1280
                let encodeQuality: CGFloat = isCroppedWindow ? 0.62 : 0.66

                let axSnapshot = try await AccessibilityReader.readForDecision(
                    pid: activeContext.pid,
                    fallbackRect: decisionRect,
                    query: goal
                )
                try Task.checkCancellation()

                let evidence = axSnapshot.evidenceForCapturedFrame
                let screenshotDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
                    stepIndex: 1,
                    goal: goal,
                    mode: config.policy.mode,
                    appName: activeContext.appName,
                    previousAppName: nil,
                    windowTitle: activeContext.windowTitle,
                    previousWindowTitle: nil,
                    screenHash: screenHash,
                    lastSentScreenshotHash: nil,
                    lastAction: nil,
                    lastShellOutput: nil,
                    lastTypedText: nil,
                    focusedField: axSnapshot.focusedField,
                    hadErrorOrBrake: false,
                    modelRequestedScreenshot: false,
                    permissionDialogVisible: false,
                    hasControlEvidence: evidence.hasControls
                ))
                let jpegData: Data
                var markedIDs: [Int] = []
                if screenshotDecision.shouldAttachImage {
                    let marksEnabled = ProcessInfo.processInfo.environment["SKYDIVE_SCREEN_MARKS"] != "0"
                    if marksEnabled,
                       let marked = ScreenMarks.render(
                        decisionImage,
                        snapshot: axSnapshot,
                        maxWidth: encodeMaxWidth,
                        quality: encodeQuality,
                        lastMissedClick: nil
                       ) {
                        jpegData = marked.jpeg
                        markedIDs = marked.marks.map(\.id)
                    } else {
                        jpegData = try CapturedFrame.encodeJPEG(
                            image: decisionImage,
                            context: self.ciContext,
                            maxWidth: encodeMaxWidth,
                            quality: encodeQuality
                        )
                    }
                } else {
                    jpegData = Data()
                }

                let recalledText: String? = {
                    guard config.policy.useComputerMemory else { return nil }
                    let formatted = ComputerMemory.formatForPrompt(self.memory.recall(query: goal, limit: 5))
                    return formatted.isEmpty ? nil : formatted
                }()
                let inventory = await WindowLocator.displayInventory(currentDisplayID: target.display.displayID)
                let stepInput = StepInput(
                    goal: goal,
                    mode: config.policy.mode,
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    elements: axSnapshot.elements.map(\.model),
                    history: [],
                    plan: nil,
                    reflectionHint: nil,
                    memoryContext: recalledText,
                    focusedField: axSnapshot.focusedField,
                    isCroppedWindow: isCroppedWindow,
                    displayInventory: inventory.text.isEmpty ? nil : inventory.text,
                    jpeg: jpegData,
                    markedIDs: markedIDs
                )
                var preThread = startingThread ?? ContextThread(contextWindow: 128_000)
                preThread.appendInstruction(StreamedPlanner.formatGoalInstruction(
                    goal: stepInput.goal,
                    mode: stepInput.mode,
                    memoryContext: stepInput.memoryContext,
                    priorConversationContext: priorConversationContext
                ))
                StreamedPlanner.appendStepObservation(
                    to: &preThread,
                    input: stepInput,
                    stepIndex: 1,
                    lastOutcome: nil,
                    priorConversationContext: priorConversationContext,
                    screenshotDecision: screenshotDecision,
                    verificationReceipt: nil
                )
                let (streamBody, _) = try StreamedPlanner.buildStreamPayload(thread: &preThread, allowRethink: false)
                let streamReq = StreamedPlanner.makeStreamRequest(body: streamBody, apiKey: apiKey)
                let (bytes, response) = try await self.speculativeTransport.session.bytes(for: streamReq)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    _ = self.speculativeCoordinator.cancel(specID: specID, reason: "http_error")
                    return
                }

                var lineBuffer = StreamedPlanner.LineBuffer()
                var shellAcc: StreamedPlanner.ShellAccumulator?
                var collectedRawLines: [String] = []
                var collectedActions: [AgentAction] = []
                var totalTokens = 0
                var done = false

                func collectLine(_ raw: String) -> Bool {
                    if var acc = shellAcc {
                        switch acc.append(line: raw) {
                        case .consumed:
                            shellAcc = acc
                            return false
                        case .finished(let command):
                            shellAcc = nil
                            guard !command.isEmpty, command.count <= 8000 else { return false }
                            collectedRawLines.append("shell \(command)")
                            collectedActions.append(.runShell(command: command))
                            return true
                        }
                    }
                    if collectedActions.isEmpty, let acc = StreamedPlanner.ShellAccumulator.tryStart(line: raw) {
                        shellAcc = acc
                        return false
                    }
                    guard let directive = StreamedPlanner.parseLine(raw, allowRethink: false) else {
                        return false
                    }
                    switch directive {
                    case .rethink, .ignore, .requestScreenshot:
                        return true
                    case .action(let parsed, let endsStep):
                        let filled = parsed.filledLabel { axSnapshot.element(id: $0)?.model.title }
                        collectedRawLines.append(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                        collectedActions.append(filled)
                        return filled.isTerminal || endsStep || collectedActions.count >= StreamedPlanner.callsPerStep
                    }
                }

                for try await sseLine in bytes.lines {
                    try Task.checkCancellation()
                    switch StreamedPlanner.parseSSELine(sseLine) {
                    case .delta(let chunk):
                        for completeLine in lineBuffer.push(chunk) {
                            if collectLine(completeLine) {
                                done = true
                                break
                            }
                        }
                    case .usage(let pt, let ct):
                        totalTokens = pt + ct
                    case .done:
                        if let trailing = lineBuffer.flush() {
                            _ = collectLine(trailing)
                        }
                        if let acc = shellAcc {
                            let cmd = acc.finish()
                            if !cmd.isEmpty && cmd.count <= 8000 {
                                collectedRawLines.append("shell \(cmd)")
                                collectedActions.append(.runShell(command: cmd))
                            }
                        }
                        done = true
                    case .ignore:
                        break
                    }
                    if done { break }
                }
                if !done {
                    if let trailing = lineBuffer.flush() {
                        _ = collectLine(trailing)
                    }
                }
                try Task.checkCancellation()

                let latencyMs = Int(monotonicMs() - prepStartMs)
                let snapshot = SpeculativePrePlanSnapshot(
                    specID: specID,
                    goal: goal,
                    mode: config.policy.mode,
                    targetAppName: activeContext.appName,
                    targetWindowTitle: activeContext.windowTitle,
                    screenHash: screenHash,
                    preparedAtMs: monotonicMs(),
                    payload: .streamedLines(
                        rawLines: collectedRawLines,
                        parsedActions: collectedActions,
                        tokens: totalTokens,
                        latencyMs: latencyMs
                    )
                )
                if self.speculativeCoordinator.markReady(generation: gen, snapshot: snapshot) {
                    self.speculativeBaselineSamples = samples
                    logger.log("SPECULATIVE_PREPLAN_READY specID=\(specID) actions=\(collectedActions.count) latencyMs=\(latencyMs)")
                }
            } catch {
                _ = self.speculativeCoordinator.cancel(specID: specID, reason: "prep_failed")
            }
        }
    }

    func cancelSpeculativePrePlan(specID: String?, reason: String = "cancelled") {
        guard speculativeCoordinator.cancel(specID: specID, reason: reason) != nil else { return }
        speculativeTask?.cancel()
        speculativeTask = nil
        speculativeBaselineSamples = nil
        speculativeTransport.cancel(reason: reason)
    }

    private func consumeSpeculativePrePlan(
        specID: String?,
        goal: String,
        mode: AgentMode,
        currentAppName: String?,
        currentWindowTitle: String?,
        liveImage: CGImage?,
        changeRatioThreshold: Double
    ) async -> SpeculativePrePlanCoordinator.ConsumeResult {
        if speculativeCoordinator.isPreparing(specID: specID, goal: goal, mode: mode),
           let task = speculativeTask {
            // Await the already in-flight pre-plan instead of discarding half-finished LLM inference.
            await task.value
        }
        guard case .ready(let candidate) = speculativeCoordinator.status else {
            return .miss(reason: "not_ready")
        }
        // Check subtle screen drift via ChangeGate (tolerates blinking cursors / menu clock ticks < 2.5%).
        var effectiveLiveHash: UInt64? = candidate.screenHash
        if let expectedSamples = speculativeBaselineSamples, let liveImage {
            let liveSamples = ScreenChangeStream.downsampleRGB(cgImage: liveImage)
            if expectedSamples.count == liveSamples.count, !expectedSamples.isEmpty {
                var gate = ChangeGate(pixelDeltaThreshold: 28, changedRatioThreshold: changeRatioThreshold)
                _ = gate.evaluate(expectedSamples)
                let diff = gate.evaluate(liveSamples)
                if diff.changed {
                    effectiveLiveHash = diff.screenHash == candidate.screenHash ? (diff.screenHash ^ 1) : diff.screenHash
                }
            }
        }
        if let currentWindowTitle, !currentWindowTitle.isEmpty,
           !candidate.targetWindowTitle.isEmpty,
           currentWindowTitle != candidate.targetWindowTitle {
            _ = speculativeCoordinator.cancel(specID: candidate.specID, reason: "window_title_drifted")
            speculativeBaselineSamples = nil
            return .miss(reason: "window_title_drifted")
        }
        speculativeBaselineSamples = nil
        return speculativeCoordinator.consumeIfValid(
            specID: specID,
            goal: goal,
            mode: mode,
            currentAppName: currentAppName,
            currentScreenHash: effectiveLiveHash,
            nowMs: monotonicMs()
        )
    }

    init(overlay: ScreenOverlay, takeover: TakeoverMonitor, memory: ComputerMemory) {
        self.overlay = overlay
        self.takeover = takeover
        self.memory = memory
        self.input = InputController(takeover: takeover)
        self.input.onClick = { [weak overlay] point in
            overlay?.clickEffect(quartzPoint: point, style: .acting)
        }
    }

    func warmupConnections(force: Bool = false) {
        transport.warmupConnections(force: force)
    }

    func run(
        goal: String,
        apiKey: String?,
        config: EngineConfig,
        priorConversationContext: String? = nil,
        initialContextThread: ContextThread? = nil,
        specID: String? = nil,
        onContextThreadUpdate: (@MainActor (ContextThread) -> Void)? = nil,
        logger: RunLogger = RunLogger(),
        emit: @escaping @MainActor (TaskEvent) -> Void,
        setCompact: @escaping @MainActor (Bool) -> Void,
        confirm: @escaping @MainActor (ConfirmationRequest) async -> Bool,
        waitForGuideAdvance: @escaping @MainActor () async -> Void,
        onTakeover: @escaping @MainActor (String) -> Void
    ) async throws {
        let trace = logger.startTrace(mode: config.policy.mode)
        do {
            try await runSteps(goal: goal, apiKey: apiKey, config: config,
                               priorConversationContext: priorConversationContext, initialContextThread: initialContextThread,
                               specID: specID, onContextThreadUpdate: onContextThreadUpdate, logger: logger, trace: trace,
                               emit: { event in trace.observe(event); emit(event) },
                               setCompact: setCompact, confirm: { request in
                                   let approved = await confirm(request)
                                   trace.approval(approved)
                                   return approved
                               }, waitForGuideAdvance: waitForGuideAdvance, onTakeover: onTakeover)
            trace.finish()
        } catch {
            let reason = Task.isCancelled ? ExecutionTrace.Reason.cancelled : RunLogger.classify(error)
            trace.finish(reason == .cancelled ? .cancelled : reason == .interrupted ? .interrupted : .failed, reason: reason)
            throw error
        }
    }

    private func runSteps(
        goal: String,
        apiKey: String?,
        config: EngineConfig,
        priorConversationContext: String?,
        initialContextThread: ContextThread?,
        specID: String?,
        onContextThreadUpdate: (@MainActor (ContextThread) -> Void)?,
        logger: RunLogger, trace: ExecutionTrace,
        emit: @escaping @MainActor (TaskEvent) -> Void,
        setCompact: @escaping @MainActor (Bool) -> Void,
        confirm: @escaping @MainActor (ConfirmationRequest) async -> Bool,
        waitForGuideAdvance: @escaping @MainActor () async -> Void,
        onTakeover: @escaping @MainActor (String) -> Void
    ) async throws {
        let policy = config.policy
        let settings = config.capture
        logger.log("START mode=\(policy.mode.rawValue) decision=\(policy.decisionMode.rawValue) reflect=\(policy.reflectMode.rawValue) goal=\(goal)")
        // Hide any cold TLS+HTTP/2 handshake behind local capture/AX setup if the pool has been idle.
        warmupConnections()
        transport.setMetricsHandler { line in
            logger.log(line)
        }
        defer { transport.setMetricsHandler(nil) }
        let runStartMs = monotonicMs()
        var timing = TimingSummary()
        var omittedScreenshotCount = 0
        var burstBrakeCount = 0
        defer {
            timing.totalMs = Int(monotonicMs() - runStartMs)
            if timing.steps > 0 {
                logger.log("TIMING TOTAL steps=\(timing.steps) totalMs=\(timing.totalMs) waitMs=\(timing.waitMs) decideMs=\(timing.decideMs) executeMs=\(timing.executeMs) avgStepMs=\(timing.avgStepMs) omittedShots=\(omittedScreenshotCount) brakes=\(burstBrakeCount)")
            }
        }
        // 1. Instant local zero-latency shortcut for trivial single-step OS commands in Act mode.
        if policy.mode == .act, let localAction = LocalCommand.parse(goal) {
            trace.beginStep(1)
            defer { trace.endStep() }
            trace.decision(localAction, route: .local)
            if case .hit(let snap) = speculativeCoordinator.consumeIfValid(
                specID: specID,
                goal: goal,
                mode: policy.mode,
                currentAppName: "macOS",
                currentScreenHash: nil,
                nowMs: monotonicMs()
            ) {
                logger.log("SPECULATIVE_PREPLAN_HIT type=local specID=\(snap.specID)")
            } else {
                cancelSpeculativePrePlan(specID: nil, reason: "local_shortcut")
            }
            emit(.thinking(.local, "本地快捷执行：\(localAction.shortDescription)"))
            let emptySnap = AccessibilitySnapshot(windowRect: .zero, elements: [])
            try await waitForSpeech()
            // Direct local app/URL launches need no screen observation. The parser
            // accepts no arbitrary GUI actions, and this branch is act-only.
            let localContext = MacActionContext(snapshot: emptySnap, windowFrame: .zero, targetPID: 0,
                                                expectedYieldGen: nil, isChainedStep: false)
            try await input.traced(localAction, route: .local, trace: trace) {
                try await input.perform(localAction, in: localContext) {}
            }
            if policy.useComputerMemory {
                memory.record(appName: "macOS", windowTitle: "", visibleText: "", goal: goal, actionSummary: localAction.shortDescription, outcome: "本地直达完成")
            }
            let record = StepRecord(index: 1, summary: localAction.shortDescription, thought: "本地直达，未调用云端模型", path: .local, latencyMs: 0)
            emit(.completedStep(record, tokens: 0))
            emit(.completed("已完成：\(localAction.shortDescription)"))
            return
        }

        // 2. Verify permissions & API key before opening 8 FPS capture stream.
        guard CGPreflightScreenCaptureAccess() else {
            throw Failure("需要「屏幕录制」权限以开启 8 FPS 画面感知，请在右上角设置中授权后重启应用")
        }
        if policy.mode == .act && !AXIsProcessTrusted() {
            throw Failure("「帮我执行」需要「辅助功能」权限，请在右上角设置中授权后重试（或切换到「屏幕指引」）")
        }
        guard let apiKey, !apiKey.isEmpty else {
            throw Failure("请先在右上角「设置」中配置 DeepSeek API Key，或设置 DEEPSEEK_API_KEY 环境变量")
        }

        // 3. Acquire power assertion & monitor display wake/topology changes for long-running reliability.
        let powerAssertion = PowerAssertionGuard(reason: "OhMyDive 正在持续执行桌面任务")
        powerAssertion.acquire()
        let displayHealth = DisplayHealthMonitor()
        defer {
            displayHealth.stop()
            powerAssertion.release()
        }
        displayHealth.start { reason in
            logger.log("DISPLAY_HEALTH_EVENT reason=\(reason)")
        }

        // 4. Resolve capture target (auto-follow across displays, locked display, or locked window).
        let target = try await WindowLocator.resolveCaptureTarget(
            scope: settings.captureScope,
            lastExternalPID: settings.lastExternalPID,
            goal: goal
        )
        let capture = MacCaptureSession(target: target, settings: settings, mode: policy.mode,
                                        overlay: overlay, logger: logger, emit: emit)
        defer { capture.stop() }
        logger.log("TARGET scope=\(settings.captureScope) fullDisplay=\(capture.fullDisplay) displayID=\(capture.currentDisplayID) frame=\(capture.frame) app=\(target.descriptor.appName) pid=\(target.descriptor.pid)")
        emit(.observing("已开启 8 FPS 画面监测，等待显著变化…", appName: capture.fullDisplay ? target.descriptor.appName : target.descriptor.displayLabel))

        // Collapse floating panel into compact top capsule during Act mode so it never blocks clicks.
        if policy.mode == .act {
            overlay.startRunningCursor()
            setCompact(true)
            if target.descriptor.pid > 0, let extApp = NSRunningApplication(processIdentifier: target.descriptor.pid) {
                extApp.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
        }

        try await capture.start(target)

        var slowWorkerTask: Task<Void, Never>?

        var takeoverReason: String?
        var currentActiveAppName = target.descriptor.appName

        takeover.start(
            guideMode: policy.mode == .guide,
            onNote: { note in
                logger.log("TAKEOVER_NOTE \(note)")
            },
            onYieldStarted: { [weak self] reason, gen in
                guard let self else { return }
                logger.log("HUMAN_YIELD_START gen=\(gen) reason=\(reason)")
                // 1) Immediately release any held synthetic mouse buttons or modifiers.
                self.input.emergencyReleaseAllHeldInputs()
                // 2) Restore normal macOS cursor & clear spotlight while human drives.
                self.overlay.pauseRunningCursorForHuman()
                // 3) NACK: abort all in-flight LLM streams and background reflection for the stale frame.
                slowWorkerTask?.cancel()
                self.activeSlowWorker?.cancel()
                self.activeSlowWorker = nil
                self.transport.cancel(reason: "human_yield")
                emit(.observing("检测到\(reason)，已让权暂停，停手后按最新画面继续（双击 Esc 停止）", appName: currentActiveAppName))
            },
            onYieldResumed: { [weak self] gen in
                guard let self else { return }
                logger.log("HUMAN_YIELD_RESUME gen=\(gen)")
                if policy.mode == .act {
                    self.overlay.resumeRunningCursorAfterHuman()
                }
                emit(.observing("操作已结束，正在读取最新画面继续…", appName: currentActiveAppName))
            },
            onTakeover: { [weak self] reason in
                logger.log("TAKEOVER reason=\(reason)")
                self?.input.emergencyReleaseAllHeldInputs()
                takeoverReason = reason
                onTakeover(reason)
            }
        )
        var contextThread = initialContextThread ?? ContextThread(contextWindow: 128_000)
        // Pinned progress board: survives every KV-cache prune across multi-hour runs.
        var progressBoard = ProgressBoard(
            goal: goal,
            initialPhase: "在 \(target.descriptor.appName) 中观察当前画面并推进目标"
        )
        contextThread.setPinnedProgressBoard(progressBoard.flushForContext())
        emit(.progressBoardUpdated(progressBoard.snapshot))

        // Always append a fresh user instruction message for this turn so multi-turn follow-ups and
        // mid-task modifications preserve prior thread context (KV-cache prefix) while declaring the new goal.
        var turnInstructionAppended = false
        defer {
            slowWorkerTask?.cancel()
            activeSlowWorker?.cancel()
            activeSlowWorker = nil
            input.emergencyReleaseAllHeldInputs()
            takeover.stop()
            overlay.hide()
            // Cancel only in-flight requests while preserving the warm HTTP/2 connection pool for the next run.
            transport.cancel(reason: "run_finished")
            contextThread.setPinnedProgressBoard(progressBoard.flushForContext())
            contextThread.compact()
            onContextThreadUpdate?(contextThread)
        }

        // Shared versioned Fast/Slow coordinator (accessed on @MainActor — zero data races).
        var dualLoop = DualLoopState()
        var loopGuard = LoopGuard(maxReflections: 3)
        var watchdog = ProgressWatchdog()
        var lastActionWasWait = false
        var lastActionWasVerifiedShell = false
        var lastExecutedActionForPolicy: AgentAction?
        var lastTypedTextForPolicy: String?
        var lastSentScreenshotHash: UInt64?
        var previousObservedAppName: String?
        var previousObservedWindowTitle: String?
        var hadErrorOrBrakeOnLastStep = false
        var modelRequestedScreenshot = false
        var triedOnCurrentScreen: [String] = []
        var history: [String] = []
        var reflectionHint: String?
        var forceSyncReflectNext = false
        var loopEscalatedToDeepSeek = false
        var lastProcessedRevision = 0
        var lastScreenHash: UInt64?
        var lastUIStateDigest: UInt64?
        var lastActionCompletedMs: Double = 0
        var lastRawClickCoords: (x: Int, y: Int, rect: CGRect)?
        var previousJPEG: Data?
        var lastActionSummary: String?
        var fallbackExternalPID = settings.lastExternalPID ?? target.descriptor.pid
        var explicitlyPinnedDisplayID: CGDirectDisplayID?

        func syncProgressBoardToUI() {
            emit(.progressBoardUpdated(progressBoard.snapshot))
        }

        func flushProgressBoardIfNeeded(justPruned: Bool = false) {
            if progressBoard.shouldFlushToContext(justPruned: justPruned) {
                contextThread.setPinnedProgressBoard(progressBoard.flushForContext())
                syncProgressBoardToUI()
            }
        }

        var handledHealthGen: UInt64 = 0
        func computeUIStateDigest(appName: String, windowTitle: String, snapshot: AccessibilitySnapshot) -> UInt64 {
            var hash: UInt64 = 14695981039346656037
            func mix(_ s: String) {
                for byte in s.utf8 {
                    hash ^= UInt64(byte)
                    hash &*= 1099511628211
                }
                hash ^= 0xFF
                hash &*= 1099511628211
            }
            mix(appName)
            mix(windowTitle)
            mix(snapshot.focusedField ?? "")
            mix(snapshot.visibleTextSummary)
            for el in snapshot.elements {
                mix("\(el.model.id):\(el.model.role):\(el.model.title)=\(el.model.value)")
            }
            return hash
        }

        func resetCaptureHistory() {
            lastProcessedRevision = 0
            lastScreenHash = nil
            lastUIStateDigest = nil
            lastSentScreenshotHash = nil
            hadErrorOrBrakeOnLastStep = true
            loopGuard.resetFrameAnchor()
            lastRawClickCoords = nil
            lastActionCompletedMs = 0
        }

        func retargetDisplay(to display: SCDisplay, excludingApp: SCRunningApplication?, reason: String) async throws {
            try await capture.retargetDisplay(to: display, excludingApp: excludingApp, reason: reason)
            resetCaptureHistory()
        }

        func recoverCaptureStream(from error: Error, reasonHint: String? = nil) async throws {
            try await capture.recover(from: error, reasonHint: reasonHint, fallbackExternalPID: fallbackExternalPID,
                                      goal: goal, currentActiveAppName: currentActiveAppName,
                                      takeoverReason: { takeoverReason })
            handledHealthGen = displayHealth.wakeOrDisplayChangeGeneration
            resetCaptureHistory()
        }

        /// Evaluates effective progress after an executed step.
        /// Returns `true` when the watchdog suspended the task and called the human (caller should return immediately).
        func evaluateWatchdogAfterStep(
            frameHash: UInt64,
            axSnapshot: AccessibilitySnapshot,
            appName: String,
            windowTitle: String,
            actions: [AgentAction],
            summary: String,
            actionSucceeded: Bool,
            milestoneAdvanced: Bool
        ) -> Bool {
            let controlFingerprint = axSnapshot.elements.isEmpty ? nil : ProgressWatchdog.controlFingerprint(
                appName: appName,
                windowTitle: windowTitle,
                focusedField: axSnapshot.focusedField,
                elements: axSnapshot.elements.map(\.model)
            )
            let primaryAction = actions.first
            let actionKey = actions.map(\.fingerprint).joined(separator: "|")
            let isCreativeOrShell = actions.contains { $0.isCanvasStroke || $0.isShellCommand }
            let isScroll = primaryAction?.isScroll ?? false
            let obs = ProgressObservation(
                screenHash: frameHash,
                controlFingerprint: controlFingerprint,
                actionKey: actionKey,
                actionSummary: summary,
                actionSucceeded: actionSucceeded,
                milestoneAdvanced: milestoneAdvanced,
                isDistinctCreativeOrShellAction: isCreativeOrShell,
                isScrollAction: isScroll,
                nowMs: monotonicMs()
            )
            switch watchdog.evaluate(obs) {
            case .healthy:
                if milestoneAdvanced {
                    progressBoard.clearOpenIssues()
                    syncProgressBoardToUI()
                }
                return false

            case .switchStrategy(let directive, let reason, let attempt):
                logger.log("WATCHDOG_SWITCH attempt=\(attempt) reason=\(reason)")
                progressBoard.recordOpenIssue("第 \(attempt) 次换策略：\(reason)")
                contextThread.setPinnedProgressBoard(progressBoard.flushForContext())
                syncProgressBoardToUI()
                reflectionHint = directive
                forceSyncReflectNext = true
                emit(.observing("检测到进展停滞，已自动切换策略（第 \(attempt) 次）…", appName: appName))
                return false

            case .suspendForHuman(let reason, let suspendSummary):
                logger.log("WATCHDOG_SUSPEND reason=\(reason)")
                trace.note(.watchdog)
                progressBoard.recordOpenIssue("持续无进展已暂停：\(reason)")
                contextThread.setPinnedProgressBoard(progressBoard.flushForContext())
                syncProgressBoardToUI()
                emit(.suspended(suspendSummary))
                return true
            }
        }

        let asyncReflectEnabled = (policy.reflectMode != .off)

        func recallMemoryText() -> String? {
            guard policy.useComputerMemory else { return nil }
            let recalled = memory.recall(query: goal, limit: 5)
            let formatted = ComputerMemory.formatForPrompt(recalled)
            return formatted.isEmpty ? nil : formatted
        }

        // Non-blocking lightweight 2-frame verifier (non-thinking): runs concurrently with Fast Actor,
        // coalescing newer snapshots so verification calls never pile up.
        func launchSlowWorker(with initialRequest: ReflectionRequest) {
            let worker = Task { @MainActor in
                var currentReq: ReflectionRequest? = initialRequest
                while let req = currentReq, !Task.isCancelled {
                    emit(.slowStatus(active: true, message: "后台双帧校验中…"))
                    let reflectStart = monotonicMs()
                    let memText = recallMemoryText()
                    do {
                        let result = try await DeepSeekClient.reflect(
                            request: req,
                            memoryContext: memText,
                            apiKey: apiKey,
                            session: transport.session
                        )
                        transport.recordActivity()
                        guard !Task.isCancelled else { break }
                        let reflectMs = Int(monotonicMs() - reflectStart)
                        let outcome = dualLoop.completeReflection(result: result, forStep: req.stepIndex)

                        if outcome.accepted {
                            if let updatedPlan = result.plan {
                                emit(.planUpdated(updatedPlan))
                                progressBoard.setCurrentPhase(updatedPlan, important: true)
                                syncProgressBoardToUI()
                            }
                            if result.verdict == .correct {
                                progressBoard.recordOpenIssue("复盘纠偏：\(result.reason)")
                                syncProgressBoardToUI()
                            }
                            let tokens = result.promptTokens + result.completionTokens
                            let badge: String
                            switch result.verdict {
                            case .onTrack: badge = "复盘正常"
                            case .correct: badge = "纠偏建议"
                            case .done: badge = "验收完成"
                            case .abort: badge = "建议终止"
                            }
                            let noteText = "\(badge)：\(result.reason)"
                            let record = StepRecord(
                                index: req.stepIndex,
                                summary: noteText,
                                thought: result.hint ?? "",
                                path: .asyncReflect,
                                latencyMs: reflectMs
                            )
                            emit(.reflectionNote(record, tokens: tokens))
                            if policy.useComputerMemory {
                                memory.record(
                                    appName: req.appName,
                                    windowTitle: req.windowTitle,
                                    visibleText: "",
                                    goal: req.goal,
                                    actionSummary: "[后台校验] \(badge)",
                                    outcome: result.reason
                                )
                            }
                        }
                        currentReq = outcome.nextQueued
                    } catch {
                        guard !Task.isCancelled else { break }
                        currentReq = dualLoop.failReflection()
                    }
                }
                emit(.slowStatus(active: false, message: nil))
            }
            slowWorkerTask = worker
            activeSlowWorker = worker
        }

        func triggerAsyncReflection(_ request: ReflectionRequest) {
            guard asyncReflectEnabled else { return }
            if let immediate = dualLoop.enqueueReflection(request) {
                launchSlowWorker(with: immediate)
            }
        }

        func waitOutSecureInput(appName: String, pid: pid_t) async throws {
            overlay.pauseRunningCursorForHuman()
            emit(.observing("检测到系统安全密码输入态，已自动暂停键鼠输入，请手动完成输入…", appName: appName))
            logger.log("SECURE_INPUT_PAUSE app=\(appName) pid=\(pid)")
            trace.note(.secureInput)
            let deadline = monotonicMs() + 120_000
            while monotonicMs() < deadline {
                try Task.checkCancellation()
                if let takeoverReason { throw UserInterruption(takeoverReason) }
                if !input.isSecureInputActive(targetPID: pid) { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            if policy.mode == .act && !takeover.isYielding {
                overlay.resumeRunningCursorAfterHuman()
            }
            capture.stream.forceNextFrame()
            lastScreenHash = nil
            lastSentScreenshotHash = nil
            hadErrorOrBrakeOnLastStep = true
            loopGuard.resetFrameAnchor()
            reflectionHint = "密码安全输入已结束，请基于最新画面继续完成目标。"
            emit(.observing("安全输入已结束，正在读取最新画面继续…", appName: appName))
        }

        func handleYieldNack(stepIndex: Int, appName: String, reason: String) async throws {
            overlay.clearTarget()
            input.emergencyReleaseAllHeldInputs()
            logger.log("STEP \(stepIndex) HUMAN_YIELD_NACK gen=\(takeover.yieldGeneration) reason=\(reason)")
            trace.note(.humanYield)
            await takeover.waitForHumanMouseSettle()
            try Task.checkCancellation()
            if let takeoverReason { throw UserInterruption(takeoverReason) }
            capture.stream.forceNextFrame()
            lastScreenHash = nil
            lastSentScreenshotHash = nil
            hadErrorOrBrakeOnLastStep = true
            loopGuard.resetFrameAnchor()
            watchdog.resetAfterHumanIntervention(nowMs: monotonicMs())
            progressBoard.recordMilestone("用户手动操作后继续同步最新画面")
            progressBoard.clearOpenIssues()
            flushProgressBoardIfNeeded(justPruned: true)
            reflectionHint = "用户刚才进行了人工操作（\(reason)），已礼貌让权并作废之前的待执行动作。请基于最新画面与控件状态继续完成目标。"
            emit(.observing("正在基于最新画面重新规划…", appName: appName))
        }

        func appendHistory(_ line: String) {
            history.append(line)
            if history.count > 40 {
                history.removeFirst(history.count - 40)
            }
        }

        // Foreground System 1 Fast Loop (unlimited continuous execution unless `policy.maxSteps` is set)
        var stepIndex = 0
        while true {
            stepIndex += 1
            trace.beginStep(stepIndex)
            defer { trace.endStep() }
            if let cap = policy.maxSteps, stepIndex > cap {
                throw Failure("已达到设定的最大步骤上限（\(cap) 步），已自动停止")
            }
            try Task.checkCancellation()
            if let takeoverReason { throw UserInterruption(takeoverReason) }
            if takeover.isYielding {
                await takeover.waitForHumanMouseSettle()
                try Task.checkCancellation()
                if let takeoverReason { throw UserInterruption(takeoverReason) }
                capture.stream.forceNextFrame()
            }
            let stepYieldGen = takeover.yieldGeneration
            try await waitForSpeech()
            let observedSpeech = speechGeneration
            dualLoop.advanceFastStep(to: stepIndex)
            let stepStartMs = monotonicMs()

            // Apply any directive published asynchronously by the background Slow Loop.
            if let directive = dualLoop.consumeDirective() {
                switch directive.verdict {
                case .done:
                    emit(.completed(directive.reason))
                    return
                case .abort:
                    emit(.failed(directive.reason))
                    return
                case .correct:
                    reflectionHint = "后台慢反思纠偏：\(directive.hint ?? directive.reason)"
                case .onTrack:
                    if let hint = directive.hint, !hint.isEmpty {
                        reflectionHint = "后台规划提示：\(hint)"
                    }
                }
            }

            // Self-heal capture stream proactively if ScreenCaptureKit raised an interruption
            // or macOS just woke from sleep / changed display parameters.
            if let err = capture.stream.lastError {
                try await recoverCaptureStream(from: err)
            } else if displayHealth.wakeOrDisplayChangeGeneration != handledHealthGen {
                let reason = displayHealth.lastEventReason ?? "显示环境发生变化"
                handledHealthGen = displayHealth.wakeOrDisplayChangeGeneration
                try await recoverCaptureStream(from: CaptureStreamInterrupted(reason: reason), reasonHint: reason)
            }

            // Wait for next significantly changed frame from the 8 FPS stream (with self-healing on drop).
            // After an explicit wait action or verified shell receipt, don't stall waiting for pixels.
            let waitStartMs = monotonicMs()
            let frameTimeoutMs: Int = {
                if stepIndex == 1 { return 2500 }
                if lastActionWasVerifiedShell { return 80 }
                if lastActionWasWait { return 350 }
                return 600
            }()
            var frameResult: MacCaptureSession.FrameWaitResult
            do {
                frameResult = try await capture.nextSignificantFrame(
                    lastRevision: lastProcessedRevision,
                    previousHash: lastScreenHash,
                    postAction: stepIndex > 1 && !lastActionWasVerifiedShell,
                    afterTimestampMs: lastActionCompletedMs,
                    timeoutMs: frameTimeoutMs
                )
            } catch let interrupted as CaptureStreamInterrupted {
                try await recoverCaptureStream(from: interrupted)
                frameResult = try await capture.nextSignificantFrame(
                    lastRevision: lastProcessedRevision,
                    previousHash: lastScreenHash,
                    postAction: false,
                    afterTimestampMs: 0,
                    timeoutMs: 2200
                )
            }
            let waitMs = Int(monotonicMs() - waitStartMs)
            try Task.checkCancellation()
            if let takeoverReason { throw UserInterruption(takeoverReason) }

            // Determine current active external app; if browser is mid-redirect (raw URL title),
            // wait briefly on the 4 FPS stream so we don't waste an LLM call on a blank redirect page.
            var activeContext = capture.currentExternalContext(
                locked: settings.lockedWindowID != nil ? target.descriptor : nil,
                fallbackPID: fallbackExternalPID,
                fallbackRect: capture.frame
            )
            if stepIndex > 1 && (activeContext.windowTitle.hasPrefix("http://") || activeContext.windowTitle.hasPrefix("https://")) {
                let redirectDeadline = monotonicMs() + 700
                let redirectRev = frameResult.frame.revision
                while monotonicMs() < redirectDeadline {
                    try Task.checkCancellation()
                    if let newer = capture.stream.lastCapturedFrame, newer.revision > redirectRev {
                        frameResult = MacCaptureSession.FrameWaitResult(frame: newer, timedOut: false)
                        activeContext = capture.currentExternalContext(
                            locked: settings.lockedWindowID != nil ? target.descriptor : nil,
                            fallbackPID: fallbackExternalPID,
                            fallbackRect: capture.frame
                        )
                        if !activeContext.windowTitle.hasPrefix("http") { break }
                    }
                    try await Task.sleep(for: .milliseconds(30))
                }
            }

            if activeContext.pid > 0 { fallbackExternalPID = activeContext.pid }
            currentActiveAppName = activeContext.appName

            // Auto multi-display tracking: if the frontmost window moved to another display (via Cmd+Tab,
            // link click, or popup) or the active display geometry changed, retarget capture.stream seamlessly.
            if settings.captureScope == .auto {
                let displayChanged = (CGDisplayIsActive(capture.currentDisplayID) == 0 || CGDisplayBounds(capture.currentDisplayID) != capture.frame)
                let activeOnOtherDisplay: Bool = {
                    guard explicitlyPinnedDisplayID == nil,
                          let winFrame = activeContext.activeWindowFrame,
                          winFrame.width >= 200, winFrame.height >= 140 else { return false }
                    let inter = capture.frame.intersection(winFrame)
                    let winArea = winFrame.width * winFrame.height
                    let interArea = inter.isNull ? 0 : (inter.width * inter.height)
                    return winArea > 0 && (interArea / winArea) < 0.45
                }()
                if displayChanged || activeOnOtherDisplay {
                    if let targetWinFrame = activeContext.activeWindowFrame,
                       let resolved = try? await WindowLocator.resolveDisplay(containing: targetWinFrame),
                       resolved.display.displayID != capture.currentDisplayID || displayChanged {
                        try await retargetDisplay(to: resolved.display, excludingApp: resolved.selfApp, reason: displayChanged ? "layout-changed" : "active-window-moved")
                        activeContext.windowRect = capture.frame
                        frameResult = try await capture.nextSignificantFrame(
                            lastRevision: 0,
                            previousHash: nil,
                            postAction: false,
                            afterTimestampMs: 0,
                            timeoutMs: 1200
                        )
                    } else if displayChanged,
                              let refreshed = try? await WindowLocator.resolveCaptureTarget(scope: .auto, lastExternalPID: fallbackExternalPID) {
                        try await retargetDisplay(to: refreshed.display, excludingApp: refreshed.selfApp, reason: "display-unplugged")
                        activeContext.windowRect = capture.frame
                        frameResult = try await capture.nextSignificantFrame(
                            lastRevision: 0,
                            previousHash: nil,
                            postAction: false,
                            afterTimestampMs: 0,
                            timeoutMs: 1200
                        )
                    }
                }
            }
            explicitlyPinnedDisplayID = nil

            let inventory = await WindowLocator.displayInventory(currentDisplayID: capture.currentDisplayID)

            // Scheme 1 (Active Window Crop): when following the full display on a high-res screen,
            // automatically crop the model's image + 0..1000 coordinate space to the frontmost window
            // (with a 24pt breathing margin) whenever it occupies < 82% of the display.
            let requestedDecisionRect: CGRect = {
                guard capture.fullDisplay, let winFrame = activeContext.activeWindowFrame else { return capture.frame }
                let dispBox = CropBox(x: capture.frame.minX, y: capture.frame.minY, width: capture.frame.width, height: capture.frame.height)
                let winBox = CropBox(x: winFrame.minX, y: winFrame.minY, width: winFrame.width, height: winFrame.height)
                guard let crop = ActiveWindowCrop.compute(display: dispBox, window: winBox) else { return capture.frame }
                return CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
            }()
            let (_, decisionRect) = frameResult.frame.cropped(to: requestedDecisionRect, displayRect: capture.frame)
            let isCroppedWindow = capture.fullDisplay && decisionRect != capture.frame
            let encodeMaxWidth: CGFloat = isCroppedWindow ? 1024 : 1280
            let encodeQuality: CGFloat = isCroppedWindow ? 0.62 : 0.66
            activeContext.windowRect = decisionRect

            if !capture.fullDisplay {
                overlay.showWindowBorder(quartzRect: activeContext.windowRect, style: policy.mode == .guide ? .guiding : .acting)
            }
            let axStart = monotonicMs()
            let axQuery = [goal, dualLoop.plan, reflectionHint].compactMap { $0 }.joined(separator: "\n")
            let axSnapshot = try await AccessibilityReader.readForDecision(pid: activeContext.pid, fallbackRect: activeContext.windowRect, query: axQuery)
            let evidence = axSnapshot.evidenceForCapturedFrame
            let capabilities = policy.resolve(profile: MacActionContext.profile, evidence: evidence)
            if policy.mode == .act && !capabilities.allowsInput {
                throw Failure("辅助功能权限已失效，请重新授权或切换到屏幕指引。")
            }
            let axMs = Int(monotonicMs() - axStart)
            do {
                try capture.stream.requireActiveCapture()
            } catch let interrupted as CaptureStreamInterrupted {
                try await recoverCaptureStream(from: interrupted)
                continue
            }
            if let takeoverReason { throw UserInterruption(takeoverReason) }
            if observedSpeech != speechGeneration {
                trace.note(.speech)
                capture.stream.forceNextFrame()
                continue
            }
            // AX IPC may have taken seconds. Align the JPEG, change hash and marks to the freshest frame.
            if let locked = settings.lockedWindowID, !TargetGeometry.windowMatches(locked, rect: capture.frame) {
                throw Failure("锁定窗口已移动、缩放或关闭，请重新选择窗口后继续。")
            }
            let frame = capture.stream.latestLiveFrame ?? frameResult.frame
            let (decisionImage, _) = frame.cropped(to: decisionRect, displayRect: capture.frame)
            lastProcessedRevision = frame.revision
            let uiStateDigest = computeUIStateDigest(appName: activeContext.appName, windowTitle: activeContext.windowTitle, snapshot: axSnapshot)
            let uiStateChanged = (lastUIStateDigest != nil && uiStateDigest != lastUIStateDigest)
            let screenChanged = (lastScreenHash != frame.metrics.screenHash) || uiStateChanged
            if screenChanged { triedOnCurrentScreen = [] }
            lastScreenHash = frame.metrics.screenHash
            lastUIStateDigest = uiStateDigest
            loopGuard.observeFrame(revision: frame.revision, screenHash: frame.metrics.screenHash, uiStateDigest: uiStateDigest)
            emit(.captureStats(frame.stats))

            var cachedJPEG: Data?
            func ensureJPEG() throws -> Data {
                if let cachedJPEG { return cachedJPEG }
                let encoded = try CapturedFrame.encodeJPEG(
                    image: decisionImage,
                    context: ciContext,
                    maxWidth: encodeMaxWidth,
                    quality: encodeQuality
                )
                cachedJPEG = encoded
                return encoded
            }
            let cropLog = isCroppedWindow ? "\(Int(decisionRect.width))x\(Int(decisionRect.height))" : "full"
            logger.log("STEP \(stepIndex) FRAME axMs=\(axMs) ageMs=\(Int(monotonicMs() - frame.receivedMs)) rev=\(frame.revision) timedOut=\(frameResult.timedOut) ratio=\(String(format: "%.3f", frame.metrics.ratio)) hash=\(frame.metrics.screenHash) total=\(frame.stats.totalFrames) sig=\(frame.stats.significantFrames) crop=\(cropLog) app=\(activeContext.appName)(\(activeContext.pid)) title=\(activeContext.windowTitle) axCount=\(axSnapshot.elements.count) focused=\(axSnapshot.focusedField ?? "none")")
            trace.frame(pid: activeContext.pid, app: activeContext.appName, revision: frame.revision,
                        hash: frame.metrics.screenHash, ageMs: Int(monotonicMs() - frame.receivedMs),
                        timedOut: frameResult.timedOut, controls: axSnapshot.elements.count, axMs: axMs)

            if policy.useComputerMemory {
                memory.record(
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    screenHash: frame.metrics.screenHash,
                    visibleText: axSnapshot.visibleTextSummary,
                    goal: goal
                )
            }

            if frameResult.timedOut && !lastActionWasVerifiedShell && !uiStateChanged {
                let pct = String(format: "%.1f%%", frame.stats.lastChangeRatio * 100)
                reflectionHint = "8 FPS 监测到屏幕在执行上一步后未产生显著变化（当前变化约 \(pct)）。请反思原因：操作是否已生效、是否需要换控件/滚动/按键，或任务是否已经完成。"
                forceSyncReflectNext = true
            } else {
                loopGuard.noteScreenChanged(frame.metrics.screenHash)
            }

            // Plan A: On-demand screenshot & frame-hash dedup decision.
            let permissionDialogNow = input.hasModalDialogOrSheet(pid: activeContext.pid)
                && FocusStealGuard.permissionDialogBundles.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
            let verificationReceipt = VerificationReceipt.parse(from: input.lastShellOutput)
            let screenshotDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
                stepIndex: stepIndex,
                goal: goal,
                mode: policy.mode,
                appName: activeContext.appName,
                previousAppName: previousObservedAppName,
                windowTitle: activeContext.windowTitle,
                previousWindowTitle: previousObservedWindowTitle,
                screenHash: frame.metrics.screenHash,
                lastSentScreenshotHash: lastSentScreenshotHash,
                lastAction: lastExecutedActionForPolicy,
                lastShellOutput: input.lastShellOutput,
                lastTypedText: lastTypedTextForPolicy,
                focusedField: axSnapshot.focusedField,
                hadErrorOrBrake: hadErrorOrBrakeOnLastStep,
                modelRequestedScreenshot: modelRequestedScreenshot,
                permissionDialogVisible: permissionDialogNow,
                hasControlEvidence: evidence.hasControls
            ))
            let shouldAttachScreenshot = screenshotDecision.shouldAttachImage
            trace.planning(attachImage: shouldAttachScreenshot, waitMs: waitMs)
            if !shouldAttachScreenshot {
                omittedScreenshotCount += 1
            }
            switch screenshotDecision {
            case .attachImage(let reason):
                logger.log("STEP \(stepIndex) SCREENSHOT mode=attach reason=\(reason)")
            case .omitImage(_, let reason):
                logger.log("STEP \(stepIndex) SCREENSHOT mode=omit reason=\(reason) savedTotal=\(omittedScreenshotCount)")
            }
            // Consume one-shot screenshot triggers and record observed app/window for the next turn.
            modelRequestedScreenshot = false
            hadErrorOrBrakeOnLastStep = false
            previousObservedAppName = activeContext.appName
            previousObservedWindowTitle = activeContext.windowTitle

            // Dispatch non-blocking background lightweight verifier when appropriate:
            // Skip async visual reflection when this step already succeeded via hard text-only receipt.
            if asyncReflectEnabled && !forceSyncReflectNext && shouldAttachScreenshot {
                let shouldAsyncInitialPlan = (stepIndex == 1 && goal.count >= 24 && dualLoop.plan == nil)
                let shouldAsyncPostStep = (stepIndex > 1 && previousJPEG != nil) && (
                    policy.reflectMode == .always || (policy.reflectMode == .onDemand && stepIndex % 3 == 0)
                )
                if shouldAsyncInitialPlan || shouldAsyncPostStep {
                    let jpegForReflect = try ensureJPEG()
                    let req = ReflectionRequest(
                        goal: goal,
                        mode: policy.mode,
                        appName: activeContext.appName,
                        windowTitle: activeContext.windowTitle,
                        elements: axSnapshot.elements.map(\.model),
                        history: history,
                        currentPlan: dualLoop.plan,
                        stepIndex: stepIndex,
                        lastActionSummary: lastActionSummary,
                        triggerReason: shouldAsyncInitialPlan ? "任务初始化异步规划" : "动作前后两帧异步复盘",
                        beforeJPEG: previousJPEG,
                        afterJPEG: jpegForReflect
                    )
                    triggerAsyncReflection(req)
                }
            }

            let limitHint: String? = {
                guard let cap = policy.maxSteps else { return nil }
                let remainingSteps = cap - stepIndex
                if remainingSteps <= 0 {
                    return "这是最后一步：若任务已达成请立即调用 done 并总结；若确实无法完成请调用 fail 说明原因。"
                } else if remainingSteps == 1 {
                    return "即将到达预设上限：请收尾，能达成时立即调用 done。"
                }
                return nil
            }()
            let effectiveHint = [reflectionHint, limitHint].compactMap { $0 }.joined(separator: "\n")
            let decideStart = monotonicMs()
            let decision: StepDecision
            do {
                // Skip Set-of-Marks rendering and JPEG encoding completely when Plan A omits the screenshot.
                let marksEnabled = ProcessInfo.processInfo.environment["SKYDIVE_SCREEN_MARKS"] != "0"
                let showMissedCrosshair: (x: Int, y: Int)? = {
                    guard shouldAttachScreenshot,
                          let lastRaw = lastRawClickCoords,
                          lastRaw.rect == decisionRect,
                          (frameResult.timedOut || frame.metrics.ratio < 0.025 || !effectiveHint.isEmpty) else { return nil }
                    return (lastRaw.x, lastRaw.y)
                }()
                let markStart = monotonicMs()
                let marked = (shouldAttachScreenshot && marksEnabled) ? ScreenMarks.render(
                    decisionImage,
                    snapshot: axSnapshot,
                    maxWidth: encodeMaxWidth,
                    quality: encodeQuality,
                    lastMissedClick: showMissedCrosshair
                ) : nil
                if shouldAttachScreenshot, marksEnabled, let marked {
                    let missLog = showMissedCrosshair.map { " miss=(\($0.x),\($0.y))" } ?? ""
                    logger.log("STEP \(stepIndex) MARKS count=\(marked.marks.count) ms=\(Int(monotonicMs()-markStart))\(missLog)")
                }
                let fallbackJPEG: Data
                if shouldAttachScreenshot {
                    fallbackJPEG = try marked?.jpeg ?? ensureJPEG()
                    lastSentScreenshotHash = frame.metrics.screenHash
                } else {
                    fallbackJPEG = Data()
                }
                let fallbackInput = StepInput(
                    goal: goal,
                    mode: policy.mode,
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    elements: axSnapshot.elements.map(\.model),
                    history: history,
                    plan: dualLoop.plan,
                    reflectionHint: effectiveHint.isEmpty ? nil : effectiveHint,
                    memoryContext: recallMemoryText(),
                    focusedField: axSnapshot.focusedField,
                    isCroppedWindow: isCroppedWindow,
                    displayInventory: inventory.text.isEmpty ? nil : inventory.text,
                    jpeg: fallbackJPEG, markedIDs: marked?.marks.map(\.id) ?? []
                )
                if !turnInstructionAppended {
                    contextThread.appendInstruction(StreamedPlanner.formatGoalInstruction(
                        goal: fallbackInput.goal,
                        mode: fallbackInput.mode,
                        memoryContext: fallbackInput.memoryContext,
                        priorConversationContext: priorConversationContext
                    ))
                    turnInstructionAppended = true
                }
                StreamedPlanner.appendStepObservation(
                    to: &contextThread,
                    input: fallbackInput,
                    stepIndex: stepIndex,
                    lastOutcome: history.last,
                    priorConversationContext: priorConversationContext,
                    screenshotDecision: screenshotDecision,
                    verificationReceipt: verificationReceipt
                )
                flushProgressBoardIfNeeded()
                var handledByStream = false
                // The reflection hint is already part of the stream payload, so a timed-out frame or
                // a loop hint no longer forces a slower structured round-trip.
                let useStreamedFast = (policy.mode == .act)
                var yieldedMidStep = false
                var secureInputHit = false
                var captureInterruptedMidStep: CaptureStreamInterrupted?
                var recoverableFailureInStream: (action: AgentAction, summary: String)?
                if useStreamedFast {
                    emit(.thinking(.streamedFast, "流式快决策中…"))
                    let payloadStartMs = monotonicMs()
                    var (streamBody, pruneReport) = try StreamedPlanner.buildStreamPayload(
                        thread: &contextThread,
                        allowRethink: false
                    )
                    if pruneReport.prunedCount > 0 {
                        flushProgressBoardIfNeeded(justPruned: true)
                    }
                    let payloadMs = Int(monotonicMs() - payloadStartMs)
                    logger.log("STEP \(stepIndex) CONTEXT tokens=\(pruneReport.tokensAfter) pruned=\(pruneReport.prunedCount) shots=\(pruneReport.activeScreenshots) states=\(pruneReport.activeStates)")
                    do {
                        var prePlannedStep: (rawLines: [String], tokens: Int)?
                        if stepIndex == 1 {
                            switch await consumeSpeculativePrePlan(
                                specID: specID,
                                goal: goal,
                                mode: policy.mode,
                                currentAppName: activeContext.appName,
                                currentWindowTitle: activeContext.windowTitle,
                                liveImage: frame.image,
                                changeRatioThreshold: settings.changeRatioThreshold
                            ) {
                            case .hit(let snap):
                                if case .streamedLines(let rawLines, _, let tokens, let prepLatencyMs) = snap.payload {
                                    prePlannedStep = (rawLines, tokens)
                                    logger.log("STEP 1 SPECULATIVE_PREPLAN_HIT specID=\(snap.specID) lines=\(rawLines.count) savedMs=\(prepLatencyMs)")
                                }
                            case .miss(let missReason):
                                if let specID, !specID.isEmpty {
                                    logger.log("STEP 1 SPECULATIVE_PREPLAN_MISS specID=\(specID) reason=\(missReason)")
                                }
                            }
                        }

                        var streamBytes: URLSession.AsyncBytes?
                        var statusCode = 0
                        if prePlannedStep != nil {
                            statusCode = 200
                        } else {
                            while true {
                                let streamReq = StreamedPlanner.makeStreamRequest(body: streamBody, apiKey: apiKey)
                                let (bytes, response) = try await transport.session.bytes(for: streamReq)
                                transport.recordActivity()
                                statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                                if statusCode == 413, let dropped = contextThread.shrinkOn413(status: 413) {
                                    logger.log("STEP \(stepIndex) HTTP_413_SHRINK dropped=\(dropped) shots=\(contextThread.activeScreenshotCount)")
                                    streamBody = try StreamedPlanner.buildStreamPayload(
                                        projectedFrom: contextThread,
                                        allowRethink: false
                                    )
                                    continue
                                }
                                streamBytes = bytes
                                break
                            }
                        }
                        if statusCode == 200, (prePlannedStep != nil || streamBytes != nil) {
                            var lineBuffer = StreamedPlanner.LineBuffer()
                            var executedActions: [AgentAction] = []
                            var executedSummaries: [String] = []
                            var executedRawLines: [String] = []
                            var streamTokens = 0
                            var ttfaMs: Int?
                            var terminalAction: AgentAction?
                            var streamStopNeeded = false
                            var lastLineTypedSearchBox = false
                            var lastSearchTypeDoneMs: Double = 0
                            var lastSearchTypeHash: UInt64 = frame.metrics.screenHash
                            var focusedSearchBoxOnLine1 = false
                            var line1WasNonEditableClick = false
                            var lastTypedTextInBurst: String?
                            var firstClickHitInfo: String?
                            var requestedScreenshotInStream = false
                            let hadModalBeforeBurst = input.hasModalDialogOrSheet(pid: activeContext.pid)

                            func processDirective(_ directive: StreamedPlanner.Directive, rawLine: String) async throws -> Bool {
                                switch directive {
                                case .rethink, .ignore:
                                    return true

                                case .requestScreenshot:
                                    requestedScreenshotInStream = true
                                    logger.log("STEP \(stepIndex) STREAM_REQUEST_SCREENSHOT")
                                    return true

                                case .action(let parsedAction, let endsStep):
                                    let action = parsedAction.filledLabel { axSnapshot.element(id: $0)?.model.title }
                                    trace.decision(action, route: .stream)
                                    if action.isTerminal {
                                        terminalAction = action
                                        return true
                                    }
                                    // Stage 1 safety boundary: lines 2..5 only allow deterministic continuations.
                                    // An endsStep action (wait/scroll/back/…) is the last line anyway, so it may end the burst.
                                    if !executedActions.isEmpty && !endsStep && !StreamedPlanner.isAllowedChainedFollowUp(action) {
                                        logger.log("STEP \(stepIndex) STREAM_STOP_CHAIN action=\(action.shortDescription)")
                                        trace.skip(action, reason: .chainDisallowed)
                                        return true
                                    }
                                    // If line 1 clicked a non-editable navigation target (e.g. a contact/search result/tab),
                                    // do NOT chain another click or type before re-observing that the chat/page actually switched.
                                    if !executedActions.isEmpty && line1WasNonEditableClick {
                                        switch action {
                                        case .click, .doubleClick, .tripleClick, .rightClick, .middleClick, .modifierClick, .type, .replace:
                                            logger.log("STEP \(stepIndex) STREAM_STOP_AFTER_NAV_CLICK action=\(action.shortDescription)")
                                            trace.skip(action, reason: .navigation)
                                            return true
                                        default:
                                            break
                                        }
                                    }
                                    let isFirstLine = executedActions.isEmpty
                                    // Guard live-search dropdowns (WeCom / Spotlight) before chained Return:
                                    // wake early as soon as 8 FPS detects the dropdown rendered (130..320ms).
                                    if case .hotkey(let key, let mods) = action, key == "return", mods.isEmpty, lastLineTypedSearchBox {
                                        capture.stream.requestFreshLiveFrame()
                                        let minWait = lastSearchTypeDoneMs + 130
                                        let maxWait = lastSearchTypeDoneMs + 320
                                        while monotonicMs() < maxWait {
                                            try Task.checkCancellation()
                                            if let takeoverReason { throw UserInterruption(takeoverReason) }
                                            if monotonicMs() >= minWait,
                                               let live = capture.stream.latestLiveFrame,
                                               live.receivedMs >= lastSearchTypeDoneMs + 60,
                                               live.metrics.screenHash != lastSearchTypeHash {
                                                break
                                            }
                                            try await Task.sleep(for: .milliseconds(20))
                                        }
                                    } else if !isFirstLine {
                                        // Give web canvas apps (e.g. Excalidraw) a brief beat to activate a toolbar tool
                                        // clicked on line 1 before line 2 begins leftMouseDown/drag on the canvas.
                                        let transitionDelayMs = (action.isCanvasStroke && executedActions.last?.isCanvasStroke == false) ? 80 : 45
                                        try await Task.sleep(for: .milliseconds(transitionDelayMs))
                                    }

                                    try Task.checkCancellation()
                                    if let takeoverReason { throw UserInterruption(takeoverReason) }
                                    if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                        throw HumanYielded(reason: takeover.lastYieldReason ?? "人工操作", generation: takeover.yieldGeneration)
                                    }
                                    if observedSpeech != speechGeneration {
                                        trace.note(.speech)
                                        streamStopNeeded = true
                                        return true
                                    }
                                    try capture.stream.requireActiveCapture()


                                    // Plan C: Four Emergency Brakes before every chained action (burstIndex >= 1).
                                    if !isFirstLine {
                                        let brakeVerdict = input.checkContinuation(
                                            action, index: executedActions.count, previous: executedActions.last,
                                            snapshot: axSnapshot, pid: activeContext.pid, appName: activeContext.appName,
                                            windowTitle: activeContext.windowTitle, hadModal: hadModalBeforeBurst
                                        )
                                        if case .brake(let kind, let userNotice, let plannerHint) = brakeVerdict {
                                            burstBrakeCount += 1
                                            hadErrorOrBrakeOnLastStep = true
                                            logger.log("STEP \(stepIndex) BURST_BRAKE kind=\(kind.rawValue) action=\(action.shortDescription)")
                                            trace.skip(action, reason: .brake)
                                            reflectionHint = plannerHint
                                            emit(.observing(userNotice, appName: activeContext.appName))
                                            streamStopNeeded = true
                                            return true
                                        }
                                    }
                                    if let id = action.requestedElementID, axSnapshot.element(id: id)?.model.enabled != true {
                                        logger.log("STEP \(stepIndex) STREAM_SKIP invalid AX id=\(id)")
                                        trace.skip(action, reason: .invalidElement)
                                        reflectionHint = "上个控件编号不存在或已禁用，按当前控件列表重新定位。"
                                        streamStopNeeded = true
                                        return true
                                    }
                                    if isFirstLine {
                                        let loopStatus = loopGuard.checkBeforeExecute(screenHash: frame.metrics.screenHash, action: action)
                                        switch loopStatus {
                                        case .ok: break
                                        case .needsReflection(let hint):
                                            trace.skip(action, reason: .loopRetry)
                                            reflectionHint = hint
                                            forceSyncReflectNext = true
                                            emit(.observing("检测到重复尝试，交由 DeepSeek 决策…", appName: activeContext.appName))
                                            streamStopNeeded = true
                                            return true
                                        case .stop(let reason):
                                            trace.skip(action, reason: .loopStop)
                                            guard !loopEscalatedToDeepSeek else { throw Failure(reason) }
                                            loopEscalatedToDeepSeek = true
                                            logger.log("STEP \(stepIndex) LOOP_ESCALATE_DEEPSEEK reason=\(reason)")
                                            reflectionHint = "⚠️ 系统检测到持续循环（\(reason)）。已拦截本次重复动作，请立即做出最终决策：1) 若目标已完成请调用 action=\"done\"；2) 若确实无法自动推进请调用 action=\"fail\" 交给用户；3) 仅当有全新未尝试路径时才执行不同操作，严禁重复原动作。"
                                            forceSyncReflectNext = true
                                            emit(.observing("检测到持续循环，交由 DeepSeek 做出决策…", appName: activeContext.appName))
                                            streamStopNeeded = true
                                            return true
                                        }
                                    }

                                    let typedTextForGuard: String? = {
                                        switch action {
                                        case .type(let t, _, _, _, _), .replace(let t, _, _, _, _): return t
                                        default: return nil
                                        }
                                    }()
                                    if let typedText = typedTextForGuard {
                                        let typeGuard = loopGuard.checkTypeText(
                                            typedText,
                                            appName: activeContext.appName,
                                            windowTitle: activeContext.windowTitle,
                                            focusedField: axSnapshot.focusedField
                                        )
                                        switch typeGuard {
                                        case .ok: break
                                        case .needsReflection(let hint):
                                            trace.skip(action, reason: .loopRetry)
                                            logger.log("STEP \(stepIndex) STREAM_BLOCK_DUP_TYPE text=\(typedText)")
                                            reflectionHint = hint
                                            forceSyncReflectNext = true
                                            emit(.observing("拦截重复输入，交由 DeepSeek 决策…", appName: activeContext.appName))
                                            streamStopNeeded = true
                                            return true
                                        case .stop(let reason):
                                            trace.skip(action, reason: .loopStop)
                                            guard !loopEscalatedToDeepSeek else { throw Failure(reason) }
                                            loopEscalatedToDeepSeek = true
                                            logger.log("STEP \(stepIndex) LOOP_ESCALATE_DEEPSEEK dup_type=\(typedText)")
                                            reflectionHint = "⚠️ 检测到持续重复输入（\(reason)）。已拦截本次输入，请立即做出最终决策：若目标已完成请调用 action=\"done\"；若无法完成请调用 action=\"fail\" 交给用户；严禁再输入「\(typedText)」。"
                                            forceSyncReflectNext = true
                                            emit(.observing("拦截持续重复输入，交由 DeepSeek 决策…", appName: activeContext.appName))
                                            streamStopNeeded = true
                                            return true
                                        }
                                    }

                                    let resolvedEl = axSnapshot.element(id: action.requestedElementID)
                                    let lineTargetRect = input.resolveTargetRect(action: action, snapshot: axSnapshot, windowFrame: activeContext.windowRect)

                                    if isFirstLine && !input.hasEditableTarget(action: action, snapshot: axSnapshot, windowFrame: activeContext.windowRect, pid: activeContext.pid) {
                                        trace.skip(action, reason: .notEditable)
                                        reflectionHint = "上一步的输入动作没有落在可编辑控件上，请先聚焦输入框或提供它的 #编号。"
                                        forceSyncReflectNext = true
                                        streamStopNeeded = true
                                        return true
                                    }

                                    var safetyElement = resolvedEl?.model
                                    if safetyElement == nil, let lineTargetRect {
                                        safetyElement = input.elementModel(at: CGPoint(x: lineTargetRect.midX, y: lineTargetRect.midY))
                                    }
                                    let safety = SafetyPolicy.evaluate(
                                        action: action,
                                        element: safetyElement,
                                        appName: activeContext.appName,
                                        windowTitle: activeContext.windowTitle
                                    )
                                    switch safety {
                                    case .block(let reason):
                                        trace.skip(action, reason: .safety)
                                        reflectionHint = "上个动作被本地安全策略拦截：\(reason)。请改选安全的操作或结束任务。"
                                        forceSyncReflectNext = true
                                        streamStopNeeded = true
                                        return true
                                    case .confirm(let reason):
                                        if policy.mode == .act {
                                            let req = ConfirmationRequest(action: action, reason: reason, targetLabel: action.shortDescription)
                                            emit(.requestConfirmation(req))
                                            let approved = await confirm(req)
                                            emit(.resolvedConfirmation)
                                            try Task.checkCancellation()
                                            if let takeoverReason { throw UserInterruption(takeoverReason) }
                                            guard approved else {
                                                throw UserInterruption("已取消敏感操作：\(action.shortDescription)")
                                            }
                                        }
                                    case .allow:
                                        break
                                    }

                                    if ttfaMs == nil {
                                        ttfaMs = Int(monotonicMs() - decideStart)
                                    }
                                    emit(.acting(step: stepIndex, maxSteps: policy.maxSteps ?? 0, action: action.shortDescription, thought: "流式执行", path: .streamedFast))
                                    let hideSpotlight: Bool = {
                                        if action.isCanvasStroke { return true }
                                        if case .hover = action { return true }
                                        return false
                                    }()
                                    if isFirstLine, !hideSpotlight, let lineTargetRect {
                                        overlay.highlight(quartzRect: lineTargetRect, callout: "✦ \(action.shortDescription)", style: .acting)
                                        try await Task.sleep(for: .milliseconds(15))
                                    }

                                    if case .wait(let waitMs, _) = action {
                                        try await input.traced(action, route: .stream, trace: trace) {
                                            let maxWait = min(waitMs, 1500)
                                            let waitDeadline = monotonicMs() + Double(maxWait)
                                            let minDebounce = monotonicMs() + 180
                                            let startRev = capture.stream.currentRevision
                                            while monotonicMs() < waitDeadline {
                                                try Task.checkCancellation()
                                                if let takeoverReason { throw UserInterruption(takeoverReason) }
                                                if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                                    throw HumanYielded(reason: takeover.lastYieldReason ?? "人工操作", generation: takeover.yieldGeneration)
                                                }
                                                if monotonicMs() >= minDebounce && capture.stream.currentRevision > startRev { break }
                                                try await Task.sleep(for: .milliseconds(30))
                                            }
                                        }
                                    } else if case .switchDisplay(let displayIndex) = action {
                                        try await input.traced(action, route: .stream, trace: trace) {
                                            let resolved = try await WindowLocator.resolveDisplay(byIndex: displayIndex)
                                            try await retargetDisplay(to: resolved.display, excludingApp: resolved.selfApp, reason: "switch_display(\(displayIndex))")
                                            explicitlyPinnedDisplayID = resolved.display.displayID
                                        }
                                    } else {
                                        do {
                                            let context = MacActionContext(snapshot: axSnapshot, windowFrame: activeContext.windowRect,
                                                                           targetPID: activeContext.pid, expectedYieldGen: stepYieldGen,
                                                                           isChainedStep: !isFirstLine)
                                            try await input.traced(action, route: .stream, trace: trace) {
                                                try await capabilities.dispatch(action, to: input, context: context, chained: context.isChainedStep) {
                                                    try capture.validateTarget(action, rect: lineTargetRect, element: resolvedEl,
                                                                               lockedWindow: settings.lockedWindowID, observed: frame)
                                                }
                                            }
                                        } catch let failErr as Failure where action.isShellCommand || { if case .openApp = action { return true }; return false }() {
                                            overlay.clearTarget()
                                            let msg = failErr.errorDescription ?? failErr.localizedDescription
                                            logger.log("STEP \(stepIndex) STREAM_RECOVERABLE_ERR action=\(action.shortDescription) err=\(msg)")
                                            hadErrorOrBrakeOnLastStep = true
                                            reflectionHint = "上一步动作失败（\(msg)），请改用正确英文应用名或 shell 命令重试。"
                                            appendHistory("\(action.shortDescription) → 失败：\(msg)")
                                            progressBoard.recordOpenIssue("失败：\(action.shortDescription)（\(msg)）")
                                            syncProgressBoardToUI()
                                            recoverableFailureInStream = (action, "\(action.shortDescription)：\(msg)")
                                            streamStopNeeded = true
                                            return true
                                        }
                                    }
                                    overlay.clearTarget()
                                    if isFirstLine {
                                        if LoopGuard.shouldRecordExecution(action: action, shellOutput: input.lastShellOutput) {
                                            loopGuard.recordExecuted(screenHash: frame.metrics.screenHash, action: action)
                                        }
                                        let clickedLabel: String = {
                                            switch action {
                                            case .click(_, _, _, let l), .doubleClick(_, _, _, let l), .rightClick(_, _, _, let l): return l
                                            default: return ""
                                            }
                                        }()
                                        let navChromeRoles: Set<String> = [
                                            "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXRadioButton",
                                            "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle"
                                        ]
                                        let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
                                        let isEditableEl = resolvedEl.map { editableRoles.contains($0.model.role) } ?? false
                                        let isNavChromeEl = resolvedEl.map { navChromeRoles.contains($0.model.role) } ?? false
                                        let isEditableLabel = clickedLabel.contains("搜索") || clickedLabel.contains("输入") || clickedLabel.contains("发帖")
                                            || clickedLabel.contains("正文") || clickedLabel.contains("文档") || clickedLabel.contains("文本")
                                            || clickedLabel.contains("编辑") || clickedLabel.contains("单元格") || clickedLabel.contains("笔记")
                                            || clickedLabel.localizedCaseInsensitiveContains("search")
                                            || clickedLabel.localizedCaseInsensitiveContains("input")
                                            || clickedLabel.localizedCaseInsensitiveContains("happening")
                                            || clickedLabel.localizedCaseInsensitiveContains("message")
                                            || clickedLabel.localizedCaseInsensitiveContains("body")
                                            || clickedLabel.localizedCaseInsensitiveContains("document")
                                            || clickedLabel.localizedCaseInsensitiveContains("editor")
                                            || clickedLabel.localizedCaseInsensitiveContains("text")
                                            || clickedLabel.localizedCaseInsensitiveContains("cell")
                                        let hitLooksEditable = input.lastClickHit.map { hit in
                                            editableRoles.contains(where: { hit.contains($0) })
                                        } ?? false
                                        let hitLooksNavChrome = input.lastClickHit.map { hit in
                                            navChromeRoles.contains(where: { hit.contains($0) })
                                        } ?? false
                                        if case .click(let cid, let cx, let cy, _) = action {
                                            // Only block chained type/click after clicking a true navigation/chrome control
                                            // (buttons, links, menu items, tabs), NOT when clicking a document canvas / scroll area
                                            // or in-place keypad/calculator digits (e.g. clicking 9, 9, ×, 1, 0, 0 in one burst).
                                            let isInPlaceKeypad = LoopGuard.isRepeatableKeypadOrStepperAction(action)
                                                || activeContext.appName.localizedCaseInsensitiveContains("calculator")
                                                || activeContext.appName.contains("计算器")
                                            line1WasNonEditableClick = (isNavChromeEl || hitLooksNavChrome)
                                                && !(isEditableEl || isEditableLabel || hitLooksEditable || isInPlaceKeypad)
                                            if let hit = input.lastClickHit, !hit.isEmpty {
                                                firstClickHitInfo = hit
                                            }
                                            if cid == nil, let cx, let cy {
                                                lastRawClickCoords = (cx, cy, decisionRect)
                                            } else {
                                                lastRawClickCoords = nil
                                            }
                                        } else {
                                            lastRawClickCoords = nil
                                        }
                                        let isSearchEl = resolvedEl.map {
                                            $0.model.role == "AXSearchField" || $0.model.title.contains("搜索") || $0.model.title.localizedCaseInsensitiveContains("search")
                                        } ?? false
                                        if isSearchEl || clickedLabel.contains("搜索") || clickedLabel.localizedCaseInsensitiveContains("search") {
                                            focusedSearchBoxOnLine1 = true
                                        }
                                    }
                                    let entryPayload: (text: String, tid: Int?, submit: Bool)? = {
                                        switch action {
                                        case .type(let t, let tid, _, _, let s), .replace(let t, let tid, _, _, let s):
                                            return (t, tid, s)
                                        default:
                                            return nil
                                        }
                                    }()
                                    if let entry = entryPayload {
                                        let el = axSnapshot.element(id: entry.tid)
                                        let isSearch = focusedSearchBoxOnLine1
                                            || (el.map { $0.model.role == "AXSearchField" || $0.model.title.contains("搜索") || $0.model.title.localizedCaseInsensitiveContains("search") } ?? false)
                                            || (axSnapshot.focusedField?.contains("AXSearchField") == true)
                                        lastLineTypedSearchBox = isSearch
                                        if isSearch {
                                            lastSearchTypeDoneMs = monotonicMs()
                                            lastSearchTypeHash = capture.stream.latestLiveFrame?.metrics.screenHash ?? frame.metrics.screenHash
                                        }
                                        lastTypedTextInBurst = entry.text
                                        if entry.submit {
                                            loopGuard.recordSubmittedText(entry.text, appName: activeContext.appName, windowTitle: activeContext.windowTitle)
                                        }
                                    } else {
                                        if case .hotkey(let key, let mods) = action, key == "return", mods.isEmpty, let submitted = lastTypedTextInBurst {
                                            loopGuard.recordSubmittedText(submitted, appName: activeContext.appName, windowTitle: activeContext.windowTitle)
                                        }
                                        lastLineTypedSearchBox = false
                                    }
                                    executedActions.append(action)
                                    executedRawLines.append(rawLine.trimmingCharacters(in: .whitespacesAndNewlines))
                                    let coordSuffix: String = {
                                        switch action {
                                        case .click(nil, let x?, let y?, _), .doubleClick(nil, let x?, let y?, _),
                                             .tripleClick(nil, let x?, let y?, _), .rightClick(nil, let x?, let y?, _),
                                             .middleClick(nil, let x?, let y?, _), .modifierClick(_, nil, let x?, let y?, _),
                                             .hover(nil, let x?, let y?, _):
                                            return " (\(x),\(y))"
                                        case .drag(let fx, let fy, let tx, let ty, _):
                                            return " (\(fx),\(fy)→\(tx),\(ty))"
                                        case .drawPath(let pts, _):
                                            if let first = pts.first, let last = pts.last {
                                                return " (\(first.x),\(first.y)…\(last.x),\(last.y), \(pts.count)点)"
                                            }
                                            return ""
                                        default:
                                            return ""
                                        }
                                    }()
                                    executedSummaries.append(action.shortDescription + coordSuffix)
                                    loopEscalatedToDeepSeek = false
                                    let hitLog = input.lastClickHit.map { " hit=\($0)" } ?? ""
                                    let shellLog = input.lastShellOutput.map { " shell=\($0)" } ?? ""
                                    let shellCmdDebug: String = {
                                        guard case .runShell(let cmd) = action,
                                              let out = input.lastShellOutput,
                                              !out.hasPrefix("exit=0") else { return "" }
                                        let flat = cmd.replacingOccurrences(of: "\n", with: "↵")
                                        let clipped = flat.count <= 220 ? flat : String(flat.prefix(220)) + "…"
                                        return " cmd=\(clipped)"
                                    }()
                                    logger.log("STEP \(stepIndex) STREAM_EXEC #\(executedActions.count) ttfaMs=\(ttfaMs ?? 0) action=\(action.shortDescription)\(coordSuffix) via=\(input.lastActionMethod ?? "n/a")\(hitLog)\(shellLog)\(shellCmdDebug) endsStep=\(endsStep)")
                                    return endsStep || !capabilities.allowsChaining || executedActions.count >= StreamedPlanner.callsPerStep
                                }
                            }

                            var shellAccumulator: StreamedPlanner.ShellAccumulator?

                            func feedStreamLine(_ rawLine: String) async throws -> Bool {
                                if var acc = shellAccumulator {
                                    switch acc.append(line: rawLine) {
                                    case .consumed:
                                        shellAccumulator = acc
                                        return false
                                    case .finished(let command):
                                        shellAccumulator = nil
                                        guard !command.isEmpty, command.count <= 8000 else { return false }
                                        return try await processDirective(.action(.runShell(command: command), endsStep: true), rawLine: "shell \(command)")
                                    }
                                }
                                if executedActions.isEmpty, let acc = StreamedPlanner.ShellAccumulator.tryStart(line: rawLine) {
                                    shellAccumulator = acc
                                    return false
                                }
                                guard let directive = StreamedPlanner.parseLine(rawLine, allowRethink: false) else {
                                    return false
                                }
                                return try await processDirective(directive, rawLine: rawLine)
                            }

                            func flushPendingShell() async throws {
                                guard let acc = shellAccumulator else { return }
                                shellAccumulator = nil
                                let command = acc.finish()
                                guard !command.isEmpty, command.count <= 8000 else { return }
                                _ = try await processDirective(.action(.runShell(command: command), endsStep: true), rawLine: "shell \(command)")
                            }

                            var pendingStreamError: Error?
                            var doneReading = false
                            do {
                                if let prePlannedStep {
                                    streamTokens = prePlannedStep.tokens
                                    for rawLine in prePlannedStep.rawLines {
                                        try Task.checkCancellation()
                                        if let takeoverReason { throw UserInterruption(takeoverReason) }
                                        if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                            throw HumanYielded(reason: takeover.lastYieldReason ?? "人工操作", generation: takeover.yieldGeneration)
                                        }
                                        if try await feedStreamLine(rawLine) {
                                            doneReading = true
                                            break
                                        }
                                    }
                                    try await flushPendingShell()
                                    doneReading = true
                                } else if let bytes = streamBytes {
                                    for try await sseLine in bytes.lines {
                                        try Task.checkCancellation()
                                        if let takeoverReason { throw UserInterruption(takeoverReason) }
                                        if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                            throw HumanYielded(reason: takeover.lastYieldReason ?? "人工操作", generation: takeover.yieldGeneration)
                                        }
                                        switch StreamedPlanner.parseSSELine(sseLine) {
                                        case .delta(let chunk):
                                            for completeLine in lineBuffer.push(chunk) {
                                                if try await feedStreamLine(completeLine) {
                                                    doneReading = true
                                                    break
                                                }
                                            }
                                        case .usage(let pt, let ct):
                                            streamTokens = pt + ct
                                        case .done:
                                            if let trailing = lineBuffer.flush() {
                                                _ = try await feedStreamLine(trailing)
                                            }
                                            try await flushPendingShell()
                                            doneReading = true
                                        case .ignore:
                                            break
                                        }
                                        if doneReading { break }
                                    }
                                    if !doneReading {
                                        if let trailing = lineBuffer.flush() {
                                            _ = try await feedStreamLine(trailing)
                                        }
                                        try await flushPendingShell()
                                    }
                                }
                            } catch let stale as TargetGeometry.Stale {
                                overlay.clearTarget()
                                logger.log("STEP \(stepIndex) STREAM_SKIP stale target \(stale.reason)")
                                reflectionHint = "\(stale.reason)，未执行上一步，按新画面重新定位。"
                                emit(.observing("目标有变化，重新定位", appName: activeContext.appName))
                                streamStopNeeded = true
                            } catch is HumanYielded {
                                yieldedMidStep = true
                            } catch is SecureInputBlocked {
                                secureInputHit = true
                            } catch let interrupted as CaptureStreamInterrupted {
                                overlay.clearTarget()
                                captureInterruptedMidStep = interrupted
                            } catch {
                                // A cancelled URLSession can fail before the next SSE yield check.
                                // Commit the executed prefix before leaving the stream or recovering.
                                if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                    yieldedMidStep = true
                                } else if executedActions.isEmpty {
                                    throw error
                                } else {
                                    pendingStreamError = error
                                }
                            }

                            let interruptedBatch = yieldedMidStep || secureInputHit || captureInterruptedMidStep != nil
                            if interruptedBatch && executedActions.isEmpty {
                                contextThread.appendAssistantText("ignore")
                                handledByStream = true
                            } else if requestedScreenshotInStream && executedActions.isEmpty {
                                contextThread.appendAssistantText("screenshot")
                                modelRequestedScreenshot = true
                                capture.stream.forceNextFrame()
                                emit(.observing("模型请求查看最新画面，正在补发截图…", appName: activeContext.appName))
                                handledByStream = true
                            } else if let term = terminalAction, executedActions.isEmpty {
                                let streamLatencyMs = Int(monotonicMs() - decideStart)
                                timing.waitMs += waitMs
                                timing.decideMs += streamLatencyMs
                                timing.steps += 1
                                timing.totalMs = Int(monotonicMs() - runStartMs)
                                emit(.timing(timing))
                                switch term {
                                case .done(let summary):
                                    let finalText = summary.isEmpty ? "任务已完成" : summary
                                    if policy.useComputerMemory {
                                        memory.record(appName: activeContext.appName, windowTitle: activeContext.windowTitle, screenHash: frame.metrics.screenHash, visibleText: axSnapshot.visibleTextSummary, goal: goal, actionSummary: "任务完成", outcome: finalText)
                                    }
                                    emit(.completedStep(StepRecord(index: stepIndex, summary: "完成：\(finalText)", thought: "流式快决策确认完成", path: .streamedFast, latencyMs: streamLatencyMs, waitMs: waitMs, executeMs: 0), tokens: streamTokens))
                                    emit(.completed(finalText))
                                    return
                                case .fail(let reason):
                                    emit(.failed(reason.isEmpty ? "模型判断当前无法继续完成该任务" : reason))
                                    return
                                default:
                                    break
                                }
                            } else if !executedActions.isEmpty {
                                handledByStream = true
                                let combinedSummary = executedSummaries.joined(separator: " → ")
                                let decideLatency = ttfaMs ?? Int(monotonicMs() - decideStart)
                                let lastAct = executedActions.last!
                                lastActionCompletedMs = monotonicMs()
                                capture.stream.requestFreshLiveFrame()
                                lastExecutedActionForPolicy = lastAct
                                lastTypedTextForPolicy = lastTypedTextInBurst
                                if input.lastShellOutput.map({ !$0.hasPrefix("exit=0") }) == true {
                                    hadErrorOrBrakeOnLastStep = true
                                }

                                if policy.useComputerMemory {
                                    memory.record(appName: activeContext.appName, windowTitle: activeContext.windowTitle, screenHash: frame.metrics.screenHash, visibleText: axSnapshot.visibleTextSummary, goal: goal, actionSummary: combinedSummary)
                                }
                                triedOnCurrentScreen.append(combinedSummary)
                                let totalStepMs = Int(monotonicMs() - stepStartMs)
                                let execMs = max(0, totalStepMs - waitMs - axMs - decideLatency)
                                timing.waitMs += waitMs
                                timing.decideMs += decideLatency
                                timing.executeMs += execMs
                                timing.steps += 1
                                timing.totalMs = Int(monotonicMs() - runStartMs)
                                emit(.timing(timing))
                                logger.log("STEP \(stepIndex) STREAM_TIMING count=\(executedActions.count) waitMs=\(waitMs) axMs=\(axMs) payloadMs=\(payloadMs) ttfaMs=\(decideLatency) executeMs=\(execMs) stepMs=\(totalStepMs) tokens=\(streamTokens)")
                                emit(.completedStep(StepRecord(index: stepIndex, summary: combinedSummary, thought: "流式执行 \(executedActions.count) 步", path: .streamedFast, latencyMs: decideLatency, waitMs: waitMs, executeMs: execMs), tokens: streamTokens))
                                if let shellOut = input.lastShellOutput, !shellOut.isEmpty {
                                    appendHistory("\(combinedSummary) (\(DecisionPath.streamedFast.rawValue)) → \(shellOut)")
                                } else if let hit = firstClickHitInfo, !hit.isEmpty {
                                    appendHistory("\(combinedSummary) (\(DecisionPath.streamedFast.rawValue)) → 实际命中 \(hit)")
                                } else {
                                    appendHistory("\(combinedSummary) (\(DecisionPath.streamedFast.rawValue))")
                                }
                                contextThread.appendAssistantText(
                                    executedRawLines.isEmpty ? combinedSummary : executedRawLines.joined(separator: "\n")
                                )
                                previousJPEG = cachedJPEG ?? (asyncReflectEnabled ? (try? ensureJPEG()) : nil)
                                lastActionSummary = combinedSummary

                                let shellFailed = input.lastShellOutput.map {
                                    !$0.hasPrefix("exit=0") && !$0.hasPrefix("exit=blocked_by_permission_dialog")
                                } ?? false
                                let milestoneAdded = progressBoard.recordStepOutcome(
                                    actions: executedActions,
                                    summary: combinedSummary,
                                    appName: activeContext.appName,
                                    windowTitle: activeContext.windowTitle,
                                    shellOutput: input.lastShellOutput
                                )
                                syncProgressBoardToUI()
                                if let error = pendingStreamError { throw error }
                                if case .done(let summary)? = terminalAction {
                                    emit(.completed(summary.isEmpty ? "任务已完成" : summary))
                                    return
                                }

                                if !interruptedBatch {
                                    // Dynamic settle: wait up to settleMs (400ms), waking immediately on 4 FPS significant change.
                                    switch lastAct {
                                    case .openApp, .openURL:
                                        lastActionWasVerifiedShell = false
                                        lastActionWasWait = false
                                        let openDeadline = monotonicMs() + 650
                                        let preRev = capture.stream.currentRevision
                                        while monotonicMs() < openDeadline {
                                            try Task.checkCancellation()
                                            if capture.stream.currentRevision > preRev && monotonicMs() > openDeadline - 450 { break }
                                            try await Task.sleep(for: .milliseconds(35))
                                        }
                                        if let front = NSWorkspace.shared.frontmostApplication,
                                           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                                            fallbackExternalPID = front.processIdentifier
                                            if settings.captureScope == .auto,
                                               let updated = try? await WindowLocator.resolveCaptureTarget(scope: .auto, lastExternalPID: front.processIdentifier),
                                               updated.display.displayID != capture.currentDisplayID {
                                                try await retargetDisplay(to: updated.display, excludingApp: updated.selfApp, reason: "open-app-url")
                                            }
                                        }
                                    case .runShell(let cmd):
                                        let shellOK = input.lastShellOutput?.hasPrefix("exit=0") == true
                                        let isShortcutImport = cmd.contains(".shortcut")
                                        let hasReceipt = VerificationReceipt.parse(from: input.lastShellOutput) != nil
                                            || (shellOK && (input.lastShellOutput?.contains("stdout=") == true))
                                        lastActionWasVerifiedShell = shellOK && hasReceipt && !isShortcutImport
                                        if !lastActionWasVerifiedShell {
                                            try? await Task.sleep(for: .milliseconds(150))
                                            capture.stream.forceNextFrame()
                                        }
                                        lastActionWasWait = false
                                    case .switchDisplay:
                                        lastActionWasVerifiedShell = false
                                        lastActionWasWait = false
                                    case .wait:
                                        lastActionWasVerifiedShell = false
                                        lastActionWasWait = true
                                    case .hover:
                                        // Hover reveals subtle tooltips/menus (<2.5% pixel change); force fresh frame immediately.
                                        capture.stream.forceNextFrame()
                                        lastActionWasVerifiedShell = false
                                        lastActionWasWait = false
                                    default:
                                        // Thin canvas strokes (drag/drawPath) often change <2.5% of a full display;
                                        // force a fresh frame after a short canvas repaint settle instead of timing out 600ms.
                                        if executedActions.contains(where: \.isCanvasStroke) {
                                            try? await Task.sleep(for: .milliseconds(120))
                                            capture.stream.forceNextFrame()
                                        }
                                        lastActionWasVerifiedShell = false
                                        lastActionWasWait = false
                                    }
                                }
                                if !interruptedBatch && evaluateWatchdogAfterStep(
                                    frameHash: frame.metrics.screenHash,
                                    axSnapshot: axSnapshot,
                                    appName: activeContext.appName,
                                    windowTitle: activeContext.windowTitle,
                                    actions: executedActions,
                                    summary: combinedSummary,
                                    actionSucceeded: !shellFailed,
                                    milestoneAdvanced: milestoneAdded
                                ) {
                                    return
                                }
                            } else if streamStopNeeded {
                                hadErrorOrBrakeOnLastStep = true
                                contextThread.appendAssistantText("ignore")
                                capture.stream.forceNextFrame()
                                handledByStream = true
                                if let failed = recoverableFailureInStream {
                                    if evaluateWatchdogAfterStep(
                                        frameHash: frame.metrics.screenHash,
                                        axSnapshot: axSnapshot,
                                        appName: activeContext.appName,
                                        windowTitle: activeContext.windowTitle,
                                        actions: [failed.action],
                                        summary: failed.summary,
                                        actionSucceeded: false,
                                        milestoneAdvanced: false
                                    ) {
                                        return
                                    }
                                }
                            }
                        } else {
                            logger.log("STEP \(stepIndex) STREAM_HTTP status=\(statusCode) -> fallback structured")
                            trace.fallback(httpStatus: statusCode)
                        }
                    } catch is CancellationError {
                        if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                            yieldedMidStep = true
                            handledByStream = true
                        } else {
                            throw CancellationError()
                        }
                    } catch let interrupt as UserInterruption {
                        throw interrupt
                    } catch is HumanYielded {
                        yieldedMidStep = true
                        handledByStream = true
                    } catch is SecureInputBlocked {
                        secureInputHit = true
                        handledByStream = true
                    } catch let interrupted as CaptureStreamInterrupted {
                        captureInterruptedMidStep = interrupted
                        handledByStream = true
                    } catch let fail as Failure {
                        throw fail
                    } catch {
                        if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                            yieldedMidStep = true
                            handledByStream = true
                        } else {
                            if handledByStream { throw error }
                            logger.log("STEP \(stepIndex) STREAM_ERR \(error.localizedDescription) -> fallback structured")
                            trace.fallback(httpStatus: nil)
                        }
                    }
                }
                if yieldedMidStep {
                    try await handleYieldNack(stepIndex: stepIndex, appName: activeContext.appName, reason: takeover.lastYieldReason ?? "人工操作")
                    continue
                }
                if secureInputHit {
                    try await waitOutSecureInput(appName: activeContext.appName, pid: activeContext.pid)
                    continue
                }
                if let interrupted = captureInterruptedMidStep {
                    try await recoverCaptureStream(from: interrupted)
                    continue
                }
                if handledByStream {
                    continue
                }
                do {
                    decision = try await DeepSeekClient.nextStep(
                        thread: &contextThread,
                        mode: policy.decisionMode,
                        forceReflect: forceSyncReflectNext,
                        apiKey: apiKey,
                        session: transport.session
                    ) { pass in
                    await MainActor.run {
                        self.transport.recordActivity()
                        switch pass {
                        case .fast, .streamedFast, .local:
                            emit(.thinking(.fast, "快决策分析画面中…"))
                        case .fastRetry:
                            emit(.thinking(.fastRetry, "快决策纠偏重试中…"))
                        case .asyncReflect:
                            emit(.thinking(.asyncReflect, "后台双帧校验中…"))
                        }
                    }
                    }
                } catch {
                    if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                        try await handleYieldNack(stepIndex: stepIndex, appName: activeContext.appName, reason: takeover.lastYieldReason ?? "人工操作")
                        continue
                    }
                    throw error
                }
            }
            let latencyMs = Int(monotonicMs() - decideStart)
            logger.log("STEP \(stepIndex) DECIDE path=\(decision.path.rawValue) ms=\(latencyMs) action=\(decision.action.shortDescription) fp=\(decision.action.fingerprint) confirm=\(decision.requiresConfirmation) thought=\(decision.thought)")
            trace.decision(decision.action, route: policy.mode == .guide ? .guide : .structured)
            timing.waitMs += waitMs
            timing.decideMs += latencyMs
            timing.steps += 1
            timing.totalMs = Int(monotonicMs() - runStartMs)
            emit(.timing(timing))

            try Task.checkCancellation()
            if let takeoverReason { throw UserInterruption(takeoverReason) }

            do {
                try capture.stream.requireActiveCapture()
            } catch let interrupted as CaptureStreamInterrupted {
                try await recoverCaptureStream(from: interrupted)
                continue
            }
            // Re-check if background Slow Reflector already verified completion/abort while Fast Actor was deciding.
            if let lateDirective = dualLoop.consumeDirective() {
                switch lateDirective.verdict {
                case .done:
                    emit(.completed(lateDirective.reason))
                    return
                case .abort:
                    emit(.failed(lateDirective.reason))
                    return
                case .correct:
                    reflectionHint = "后台慢反思纠偏：\(lateDirective.hint ?? lateDirective.reason)"
                case .onTrack:
                    break
                }
            } else {
                reflectionHint = nil
            }
            forceSyncReflectNext = false

            if let updatedPlan = decision.planUpdate {
                emit(.planUpdated(updatedPlan))
                progressBoard.setCurrentPhase(updatedPlan, important: true)
                syncProgressBoardToUI()
            }

            let tokens = decision.promptTokens + decision.completionTokens

            // Terminal actions
            switch decision.action {
            case .done(let summary):
                let finalText = summary.isEmpty ? decision.thought : summary
                if policy.useComputerMemory {
                    memory.record(appName: activeContext.appName, windowTitle: activeContext.windowTitle, screenHash: frame.metrics.screenHash, visibleText: axSnapshot.visibleTextSummary, goal: goal, actionSummary: "任务完成", outcome: finalText)
                }
                let doneExecuteMs = max(0, Int(monotonicMs() - stepStartMs) - waitMs - axMs - latencyMs)
                timing.executeMs += doneExecuteMs
                emit(.completedStep(StepRecord(index: stepIndex, summary: "完成：\(finalText)", thought: decision.thought, path: decision.path, latencyMs: latencyMs, waitMs: waitMs, executeMs: doneExecuteMs), tokens: tokens))
                emit(.completed(finalText))
                return

            case .fail(let reason):
                let errText = reason.isEmpty ? "模型判断当前无法继续完成该任务" : reason
                emit(.failed(errText))
                return

            default:
                break
            }

            if let id = decision.action.requestedElementID, axSnapshot.element(id: id)?.model.enabled != true {
                logger.log("STEP \(stepIndex) SKIP invalid AX id=\(id)")
                trace.skip(decision.action, reason: .invalidElement)
                reflectionHint = "上个控件编号不存在或已禁用，按当前控件列表重新定位。"
                capture.stream.forceNextFrame()
                continue
            }

            // Loop / stagnation check: intercept duplicates and escalate persistent loops to DeepSeek to decide.
            if case .type(let typedText, _, _, _, _) = decision.action {
                let typeGuard = loopGuard.checkTypeText(
                    typedText,
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    focusedField: axSnapshot.focusedField
                )
                switch typeGuard {
                case .ok: break
                case .needsReflection(let hint):
                    trace.skip(decision.action, reason: .loopRetry)
                    reflectionHint = hint
                    forceSyncReflectNext = true
                    emit(.observing("拦截重复输入，交由 DeepSeek 决策…", appName: activeContext.appName))
                    capture.stream.forceNextFrame()
                    continue
                case .stop(let reason):
                    trace.skip(decision.action, reason: .loopStop)
                    guard !loopEscalatedToDeepSeek else { throw Failure(reason) }
                    loopEscalatedToDeepSeek = true
                    logger.log("STEP \(stepIndex) LOOP_ESCALATE_DEEPSEEK dup_type=\(typedText)")
                    reflectionHint = "⚠️ 检测到持续重复输入（\(reason)）。已拦截本次输入，请立即做出最终决策：若目标已完成请调用 action=\"done\"；若无法完成请调用 action=\"fail\" 交给用户；严禁再输入「\(typedText)」。"
                    forceSyncReflectNext = true
                    emit(.observing("拦截持续重复输入，交由 DeepSeek 决策…", appName: activeContext.appName))
                    capture.stream.forceNextFrame()
                    continue
                }
            }
            let loopStatus = loopGuard.checkBeforeExecute(screenHash: frame.metrics.screenHash, action: decision.action)
            switch loopStatus {
            case .ok:
                break
            case .needsReflection(let hint):
                trace.skip(decision.action, reason: .loopRetry)
                reflectionHint = hint
                forceSyncReflectNext = true
                emit(.observing("检测到重复尝试，交由 DeepSeek 决策…", appName: activeContext.appName))
                capture.stream.forceNextFrame()
                continue
            case .stop(let reason):
                trace.skip(decision.action, reason: .loopStop)
                guard !loopEscalatedToDeepSeek else { throw Failure(reason) }
                loopEscalatedToDeepSeek = true
                logger.log("STEP \(stepIndex) LOOP_ESCALATE_DEEPSEEK reason=\(reason)")
                reflectionHint = "⚠️ 系统检测到持续循环（\(reason)）。已拦截本次重复动作，请立即做出最终决策：1) 若目标已完成请调用 action=\"done\"；2) 若确实无法自动推进请调用 action=\"fail\" 交给用户；3) 仅当有全新未尝试路径时才执行不同操作，严禁重复原动作。"
                forceSyncReflectNext = true
                emit(.observing("检测到持续循环，交由 DeepSeek 做出决策…", appName: activeContext.appName))
                capture.stream.forceNextFrame()
                continue
            }

            let resolvedElement = axSnapshot.element(id: decision.action.requestedElementID)
            let targetRect = input.resolveTargetRect(action: decision.action, snapshot: axSnapshot, windowFrame: activeContext.windowRect)

            // Safety guardrail (same policy as the streamed path): block unsafe protocols,
            // and pause for explicit confirmation on irreversible / externally visible actions.
            var safetyElement = resolvedElement?.model
            if safetyElement == nil, let targetRect {
                safetyElement = input.elementModel(at: CGPoint(x: targetRect.midX, y: targetRect.midY))
            }
            let safety = SafetyPolicy.evaluate(
                action: decision.action,
                element: safetyElement,
                appName: activeContext.appName,
                windowTitle: activeContext.windowTitle
            )
            switch safety {
            case .block(let reason):
                trace.skip(decision.action, reason: .safety)
                reflectionHint = "上个动作被本地安全策略拦截：\(reason)。请改选安全的操作或结束任务。"
                forceSyncReflectNext = true
                capture.stream.forceNextFrame()
                continue
            case .confirm(let reason):
                if policy.mode == .act {
                    if let targetRect {
                        overlay.highlight(quartzRect: targetRect, callout: "需确认 · \(decision.action.shortDescription)", style: .confirming)
                    }
                    let req = ConfirmationRequest(action: decision.action, reason: reason, targetLabel: decision.action.shortDescription)
                    emit(.requestConfirmation(req))
                    let approved = await confirm(req)
                    emit(.resolvedConfirmation)
                    try Task.checkCancellation()
                    if let takeoverReason { throw UserInterruption(takeoverReason) }
                    guard approved else {
                        throw UserInterruption("已取消敏感操作：\(decision.action.shortDescription)")
                    }
                }
            case .allow:
                if policy.mode == .act && decision.requiresConfirmation {
                    if let targetRect {
                        overlay.highlight(quartzRect: targetRect, callout: "请确认 · \(decision.action.shortDescription)", style: .confirming)
                    }
                    let req = ConfirmationRequest(
                        action: decision.action,
                        reason: "模型标记为敏感操作：\(decision.thought)",
                        targetLabel: decision.action.shortDescription
                    )
                    emit(.requestConfirmation(req))
                    let approved = await confirm(req)
                    emit(.resolvedConfirmation)
                    try Task.checkCancellation()
                    if let takeoverReason { throw UserInterruption(takeoverReason) }
                    guard approved else {
                        throw UserInterruption("已取消敏感操作：\(decision.action.shortDescription)")
                    }
                }
            }

            // Execute (Act mode) or Draw Overlay Spotlight (Guide mode)
            if policy.mode == .guide {
                let instruction = decision.action.shortDescription
                if let targetRect {
                    overlay.highlight(quartzRect: targetRect, callout: "指引 · \(instruction)", style: .guiding)
                } else {
                    overlay.clearTarget()
                }
                emit(.guiding(step: stepIndex, maxSteps: policy.maxSteps ?? 0, instruction: instruction, path: decision.path))
                emit(.completedStep(StepRecord(index: stepIndex, summary: instruction, thought: decision.thought, path: decision.path, latencyMs: latencyMs, waitMs: waitMs, executeMs: 0), tokens: tokens))
                appendHistory("[指引] \(instruction)")
                contextThread.appendAssistantText("[指引] \(instruction)")
                previousJPEG = cachedJPEG ?? (try? ensureJPEG())
                lastActionSummary = instruction

                await capture.waitForGuideOrScreenChange( baselineRevision: lastProcessedRevision, manualAdvance: waitForGuideAdvance)
                overlay.clearTarget()
                do {
                    try capture.stream.requireActiveCapture()
                } catch let interrupted as CaptureStreamInterrupted {
                    try await recoverCaptureStream(from: interrupted)
                    continue
                }
            } else {
                emit(.acting(step: stepIndex, maxSteps: policy.maxSteps ?? 0, action: decision.action.shortDescription, thought: decision.thought, path: decision.path))
                if !decision.action.isCanvasStroke, let targetRect {
                    overlay.highlight(quartzRect: targetRect, callout: "✦ \(decision.action.shortDescription)", style: .acting)
                    try await Task.sleep(for: .milliseconds(45))
                }
                try Task.checkCancellation()
                if let takeoverReason { throw UserInterruption(takeoverReason) }
                if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                    try await handleYieldNack(stepIndex: stepIndex, appName: activeContext.appName, reason: takeover.lastYieldReason ?? "人工操作")
                    continue
                }

                if !input.hasEditableTarget(action: decision.action, snapshot: axSnapshot, windowFrame: activeContext.windowRect, pid: activeContext.pid) {
                    trace.skip(decision.action, reason: .notEditable)
                    reflectionHint = "上一步的输入动作没有落在可编辑控件上（缺少 element_id，或所给坐标处不是输入框），已跳过未执行。请在无障碍树中找到输入框（AXTextArea / AXTextField / AXSearchField，它们排在列表最前面）并提供它的 element_id 后重试。"
                    forceSyncReflectNext = true
                    emit(.observing("输入目标不是可编辑控件，已跳过并要求重选", appName: activeContext.appName))
                    capture.stream.forceNextFrame()
                    continue
                }

                if case .wait(let waitMs, _) = decision.action {
                    try await input.traced(decision.action, route: .structured, trace: trace) {
                        // Event-driven wait: wake up immediately when 8 FPS stream detects a significant change.
                        let maxWait = min(waitMs, 1500)
                        let waitDeadline = monotonicMs() + Double(maxWait)
                        let minDebounce = monotonicMs() + 180
                        let startRev = capture.stream.currentRevision
                        while monotonicMs() < waitDeadline {
                            try Task.checkCancellation()
                            if let takeoverReason { throw UserInterruption(takeoverReason) }
                            if monotonicMs() >= minDebounce && capture.stream.currentRevision > startRev {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(30))
                        }
                    }
                } else if case .switchDisplay(let displayIndex) = decision.action {
                    try await input.traced(decision.action, route: .structured, trace: trace) {
                        let resolved = try await WindowLocator.resolveDisplay(byIndex: displayIndex)
                        try await retargetDisplay(to: resolved.display, excludingApp: resolved.selfApp, reason: "switch_display(\(displayIndex))")
                        explicitlyPinnedDisplayID = resolved.display.displayID
                    }
                } else {
                    try await waitForSpeech()
                    if observedSpeech != speechGeneration {
                        trace.note(.speech)
                        overlay.clearTarget()
                        capture.stream.forceNextFrame()
                        emit(.observing("语音打断后重新观察", appName: activeContext.appName))
                        continue
                    }
                    do {
                        try capture.stream.requireActiveCapture()
                        let context = MacActionContext(snapshot: axSnapshot, windowFrame: activeContext.windowRect,
                                                       targetPID: activeContext.pid, expectedYieldGen: stepYieldGen,
                                                       isChainedStep: false)
                        try await input.traced(decision.action, route: .structured, trace: trace) {
                            try await capabilities.dispatch(decision.action, to: input, context: context, chained: context.isChainedStep) {
                                try capture.validateTarget(decision.action, rect: targetRect, element: resolvedElement,
                                                           lockedWindow: settings.lockedWindowID, observed: frame)
                                if let targetRect {
                                    let point = CGPoint(x: targetRect.midX, y: targetRect.midY)
                                    logger.log("STEP \(stepIndex) TARGET point=\(point) frame=\(capture.frame) ageMs=\(Int(monotonicMs()-frame.receivedMs))")
                                }
                            }
                        }
                    } catch let stale as TargetGeometry.Stale {
                        overlay.clearTarget()
                        logger.log("STEP \(stepIndex) SKIP stale target \(stale.reason)")
                        reflectionHint = "\(stale.reason)，未执行上一步，按新画面重新定位。"
                        emit(.observing("目标有变化，重新定位", appName: activeContext.appName))
                        capture.stream.forceNextFrame()
                        continue
                    } catch let yielded as HumanYielded {
                        try await handleYieldNack(stepIndex: stepIndex, appName: activeContext.appName, reason: yielded.reason)
                        continue
                    } catch is SecureInputBlocked {
                        try await waitOutSecureInput(appName: activeContext.appName, pid: activeContext.pid)
                        continue
                    } catch let interrupted as CaptureStreamInterrupted {
                        overlay.clearTarget()
                        try await recoverCaptureStream(from: interrupted)
                        continue
                    }
                }
                overlay.clearTarget()
                loopEscalatedToDeepSeek = false
                if LoopGuard.shouldRecordExecution(action: decision.action, shellOutput: input.lastShellOutput) {
                    loopGuard.recordExecuted(screenHash: frame.metrics.screenHash, action: decision.action)
                }
                var lastTypedStructured: String?
                if case .type(let typedText, _, _, _, let submit) = decision.action {
                    lastTypedStructured = typedText
                    if submit {
                        loopGuard.recordSubmittedText(typedText, appName: activeContext.appName, windowTitle: activeContext.windowTitle)
                    }
                }
                logger.log("STEP \(stepIndex) EXECUTED \(decision.action.shortDescription) via \(input.lastActionMethod ?? "n/a")")

                // Execute optional deterministic follow-up micro-actions (Action Chunking) in the same round-trip.
                var executedStructuredActions = [decision.action]
                var followUpYielded = false
                var followUpSecureBlocked = false
                var followUpCaptureInterrupted: CaptureStreamInterrupted?
                let hadModalBeforeFollowUp = input.hasModalDialogOrSheet(pid: activeContext.pid)
                var prevStructuredAction = decision.action
                var pendingFollowUpError: Error?
                do {
                    if capabilities.allowsChaining && !decision.followUpActions.isEmpty {
                        for (idx, followAction) in decision.followUpActions.enumerated() {
                            trace.decision(followAction, route: .followUp)
                            try Task.checkCancellation()
                            if let takeoverReason { throw UserInterruption(takeoverReason) }
                            if takeover.yieldGeneration != stepYieldGen || takeover.isYielding {
                                followUpYielded = true
                                break
                            }
                            do {
                                try capture.stream.requireActiveCapture()
                            } catch let interrupted as CaptureStreamInterrupted {
                                followUpCaptureInterrupted = interrupted
                                break
                            }

                            // Probe after settling, so focus and speech are checked at dispatch time.
                            try await Task.sleep(for: .milliseconds(45))
                            if observedSpeech != speechGeneration || voiceOccupied {
                                trace.note(.speech)
                                capture.stream.forceNextFrame()
                                break
                            }
                            // Plan C: 4-Brake guard on structured follow-up actions as well.
                            let brakeVerdict = input.checkContinuation(
                                followAction, index: idx + 1, previous: prevStructuredAction,
                                snapshot: axSnapshot, pid: activeContext.pid, appName: activeContext.appName,
                                windowTitle: activeContext.windowTitle, hadModal: hadModalBeforeFollowUp
                            )
                            if case .brake(let kind, let userNotice, let plannerHint) = brakeVerdict {
                                burstBrakeCount += 1
                                hadErrorOrBrakeOnLastStep = true
                                logger.log("STEP \(stepIndex) FOLLOW_UP_BRAKE kind=\(kind.rawValue) action=\(followAction.shortDescription)")
                                trace.skip(followAction, reason: .brake)
                                reflectionHint = plannerHint
                                emit(.observing(userNotice, appName: activeContext.appName))
                                break
                            }

                            if case .type(let followText, _, _, _, _) = followAction {
                                let fg = loopGuard.checkTypeText(followText, appName: activeContext.appName, windowTitle: activeContext.windowTitle, focusedField: axSnapshot.focusedField)
                                if fg != .ok {
                                    logger.log("STEP \(stepIndex) FOLLOW_UP blocked duplicate type: \(followText)")
                                    trace.skip(followAction, reason: .duplicateInput)
                                    break
                                }
                            }
                            if !input.hasEditableTarget(action: followAction, snapshot: axSnapshot, windowFrame: activeContext.windowRect, pid: activeContext.pid) {
                                logger.log("STEP \(stepIndex) FOLLOW_UP skipped non-editable target: \(followAction.shortDescription)")
                                trace.skip(followAction, reason: .notEditable)
                                break
                            }
                            do {
                                let context = MacActionContext(snapshot: axSnapshot, windowFrame: activeContext.windowRect,
                                                               targetPID: activeContext.pid, expectedYieldGen: stepYieldGen,
                                                               isChainedStep: true)
                                try await input.traced(followAction, route: .followUp, trace: trace) {
                                    try await capabilities.dispatch(followAction, to: input, context: context, chained: context.isChainedStep) {
                                        try capture.stream.requireActiveCapture()
                                    }
                                }
                            } catch let interrupted as CaptureStreamInterrupted {
                                followUpCaptureInterrupted = interrupted
                                break
                            } catch is HumanYielded {
                                followUpYielded = true
                                break
                            } catch is SecureInputBlocked {
                                followUpSecureBlocked = true
                                break
                            } catch let stale as TargetGeometry.Stale {
                                logger.log("STEP \(stepIndex) FOLLOW_UP stopped: \(stale.reason)")
                                reflectionHint = stale.reason
                                break
                            }
                            if case .type(let followText, _, _, _, let submit) = followAction {
                                lastTypedStructured = followText
                                if submit {
                                    loopGuard.recordSubmittedText(followText, appName: activeContext.appName, windowTitle: activeContext.windowTitle)
                                }
                            } else if case .hotkey(let key, let mods) = followAction, key == "return", mods.isEmpty, let submitted = lastTypedStructured {
                                loopGuard.recordSubmittedText(submitted, appName: activeContext.appName, windowTitle: activeContext.windowTitle)
                            }
                            executedStructuredActions.append(followAction)
                            prevStructuredAction = followAction
                            logger.log("STEP \(stepIndex) FOLLOW_UP EXECUTED \(followAction.shortDescription)")
                        }
                    }
                } catch {
                    // A cancelled follow-up must not erase the successful prefix.
                    pendingFollowUpError = error
                }
                lastActionCompletedMs = monotonicMs()
                lastExecutedActionForPolicy = prevStructuredAction
                lastTypedTextForPolicy = lastTypedStructured
                lastActionWasVerifiedShell = false
                capture.stream.requestFreshLiveFrame()
                let combinedSummary = executedStructuredActions.map(\.shortDescription).joined(separator: " → ")
                let finalActionInChain = prevStructuredAction

                if policy.useComputerMemory {
                    memory.record(
                        appName: activeContext.appName,
                        windowTitle: activeContext.windowTitle,
                        screenHash: frame.metrics.screenHash,
                        visibleText: axSnapshot.visibleTextSummary,
                        goal: goal,
                        actionSummary: combinedSummary
                    )
                }

                triedOnCurrentScreen.append(combinedSummary)
                let executeMs = max(0, Int(monotonicMs() - stepStartMs) - waitMs - axMs - latencyMs)
                timing.executeMs += executeMs
                timing.totalMs = Int(monotonicMs() - runStartMs)
                emit(.timing(timing))
                logger.log("STEP \(stepIndex) TIMING waitMs=\(waitMs) axMs=\(axMs) decideMs=\(latencyMs) executeMs=\(executeMs) stepMs=\(Int(monotonicMs() - stepStartMs))")
                emit(.completedStep(StepRecord(index: stepIndex, summary: combinedSummary, thought: decision.thought, path: decision.path, latencyMs: latencyMs, waitMs: waitMs, executeMs: executeMs), tokens: tokens))
                // Record what the click actually hit so the model can correct mis-grounded coordinates.
                if let shellOut = input.lastShellOutput, !shellOut.isEmpty {
                    appendHistory("\(combinedSummary) (\(decision.path.rawValue)) → \(shellOut)")
                } else if let hit = input.lastClickHit, !hit.isEmpty {
                    let via = input.lastActionMethod.map { "，方式 \($0)" } ?? ""
                    appendHistory("\(combinedSummary) (\(decision.path.rawValue)) → 实际命中 \(hit)\(via)")
                } else {
                    appendHistory("\(combinedSummary) (\(decision.path.rawValue))")
                }
                contextThread.appendAssistantText("\(combinedSummary)（\(decision.thought)）")
                previousJPEG = cachedJPEG ?? (asyncReflectEnabled ? (try? ensureJPEG()) : nil)
                lastActionSummary = combinedSummary
                let structuredShellFailed = input.lastShellOutput.map {
                    !$0.hasPrefix("exit=0") && !$0.hasPrefix("exit=blocked_by_permission_dialog")
                } ?? false
                let structuredMilestone = progressBoard.recordStepOutcome(
                    actions: executedStructuredActions,
                    summary: combinedSummary,
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    shellOutput: input.lastShellOutput
                )
                syncProgressBoardToUI()
                if let error = pendingFollowUpError { throw error }
                if followUpYielded {
                    try await handleYieldNack(stepIndex: stepIndex, appName: activeContext.appName, reason: takeover.lastYieldReason ?? "人工操作")
                    continue
                }
                if followUpSecureBlocked {
                    try await waitOutSecureInput(appName: activeContext.appName, pid: activeContext.pid)
                    continue
                }
                if let interrupted = followUpCaptureInterrupted {
                    try await recoverCaptureStream(from: interrupted)
                    continue
                }
                // After launching an app or opening a URL, wait smartly (exits early once switched + rendered).
                switch finalActionInChain {
                case .openApp, .openURL:
                    lastActionWasWait = false
                    let openDeadline = monotonicMs() + 650
                    let preRev = capture.stream.currentRevision
                    while monotonicMs() < openDeadline {
                        try Task.checkCancellation()
                        if capture.stream.currentRevision > preRev && monotonicMs() > openDeadline - 450 {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(35))
                    }
                    if let front = NSWorkspace.shared.frontmostApplication,
                       front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                        fallbackExternalPID = front.processIdentifier
                        if settings.captureScope == .auto,
                           let updated = try? await WindowLocator.resolveCaptureTarget(scope: .auto, lastExternalPID: front.processIdentifier),
                           updated.display.displayID != capture.currentDisplayID {
                            try await retargetDisplay(to: updated.display, excludingApp: updated.selfApp, reason: "open-app-url")
                        }
                    }
                case .runShell:
                    try? await Task.sleep(for: .milliseconds(150))
                    capture.stream.forceNextFrame()
                    lastActionWasWait = false
                case .switchDisplay:
                    lastActionWasWait = false
                default:
                    if case .wait = finalActionInChain {
                        lastActionWasWait = true
                    } else {
                        lastActionWasWait = false
                        try await Task.sleep(for: .milliseconds(30))
                    }
                }

                if evaluateWatchdogAfterStep(
                    frameHash: frame.metrics.screenHash,
                    axSnapshot: axSnapshot,
                    appName: activeContext.appName,
                    windowTitle: activeContext.windowTitle,
                    actions: executedStructuredActions,
                    summary: combinedSummary,
                    actionSucceeded: !structuredShellFailed,
                    milestoneAdvanced: structuredMilestone
                ) {
                    return
                }
            }
        }
    }
}
