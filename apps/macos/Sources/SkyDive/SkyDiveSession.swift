import LiveHarness
import Combine
import AppKit
import SwiftUI
import DiveCore

enum PermissionNeed: String, CaseIterable, Identifiable {
    case accessibility
    case screenRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: return "辅助功能"
        case .screenRecording: return "屏幕录制"
        }
    }

    var purpose: String {
        switch self {
        case .accessibility: return "点击、输入并读取窗口控件"
        case .screenRecording: return "8 FPS 画面采集与变化门控"
        }
    }

    var settingsURL: URL? {
        self == .accessibility
            ? PermissionBundleResolver.accessibilitySettingsURL
            : PermissionBundleResolver.screenRecordingSettingsURL
    }
}

/// What the tasks work on.
enum ControlTarget: Equatable {
    case mac
    case phone
}

@MainActor
final class SkyDiveSession: ObservableObject {
    // Composer & Mode
    @Published var promptText = ""
    @Published var mode: AgentMode = .act {
        didSet {
            guard oldValue != mode else { return }
            permissionReminderDismissed = false
            refreshPermissions()
            voice.syncPanelMode(mode)
        }
    }
    @Published var decisionMode: DecisionMode = .automatic
    @Published var reflectMode: ReflectMode = .onDemand
    @Published var useComputerMemory: Bool = true
    @Published var playCompletionSound: Bool = {
        if UserDefaults.standard.object(forKey: "skydive.playCompletionSound") == nil { return true }
        return UserDefaults.standard.bool(forKey: "skydive.playCompletionSound")
    }() {
        didSet {
            UserDefaults.standard.set(playCompletionSound, forKey: "skydive.playCompletionSound")
        }
    }
    /// Optional step ceiling (`nil` = unlimited continuous execution).
    @Published var maxSteps: Int? = nil
    /// Minimum fraction of sampled screen channels that must change significantly (default 2.5%).
    @Published var changeThresholdPercent: Double = 2.5
    @Published private(set) var memoryCount: Int = 0
    @Published private(set) var recentMemories: [MemoryEntry] = []

    // Window & UI state
    @Published var compact = false
    @Published private(set) var compactResultVisible = false
    @Published var showSettings = false
    @Published var showHistory = false
    @Published var shortcutRegistered = false
    @Published var taskTitle = ""
    private var taskLogger: RunLogger?

    // Target capture scope (.auto = follow active window across displays, or lock a display/window)
    @Published var availableDisplays: [DisplayDescriptor] = []
    @Published var availableWindows: [WindowDescriptor] = []
    @Published var captureScope: CaptureScope = .auto
    private(set) var lastExternalPID: pid_t?

    /// The iPhone window is open while this is `.phone`. A conversation does not go on from one device to the other.
    @Published var target: ControlTarget = .mac {
        didSet {
            guard oldValue != target else { return }
            startNewConversation(clearText: false)
            refreshPermissions()
            if target == .phone {
                phoneEngine.warmupConnections()
            }
        }
    }
    let phone = PhoneSession()
    private lazy var phoneEngine: PhoneAgentEngine = {
        let engine = PhoneAgentEngine(phone: phone)
        phone.onWarmup = { [weak engine] in engine?.warmupConnections() }
        return engine
    }()
    var onFocusPhoneWindow: (() -> Void)?
    var onFocusMainPanel: (() -> Void)?

    func focusPhoneWindow() {
        guard target == .phone else { return }
        onFocusPhoneWindow?()
    }

    func focusMainPanel() {
        compact = false
        showSettings = false
        onFocusMainPanel?()
    }

    func switchToPhoneGuide() {
        mode = .guide
        focusMainPanel()
    }

    // Permissions (managed inline in panel settings + drag-to-authorize onboarding card)
    @Published var accessibilityTrusted = AXIsProcessTrusted()
    @Published var screenRecordingAllowed = CGPreflightScreenCaptureAccess()
    @Published var permissionReminderDismissed = false
    @Published var screenRecordingNeedsRestart = false
    @Published var draggedAppForPermission = false
    @Published var permissionDragHint: String?
    private var permissionWatch: Task<Void, Never>?
    private var lastMissingPermissions: Set<PermissionNeed> = []

    var draggableAppURL: URL? {
        PermissionBundleResolver.resolveAppBundleURL()
    }

    var shouldOfferPostDragRestart: Bool {
        PermissionBundleResolver.shouldOfferPostDragRestart(
            screenRecordingGranted: screenRecordingAllowed,
            screenRecordingNeedsRestart: screenRecordingNeedsRestart,
            didDragApp: draggedAppForPermission
        )
    }

    // Task state & multi-turn session
    @Published var state = TaskSessionState()
    @Published var followUpText = ""
    @Published private(set) var conversationTurns: [ConversationTurn] = []
    private var conversation = MultiTurnSession()
    private var sharedContextThread = ContextThread(contextWindow: 128_000)
    private var activeTaskGeneration: UInt64 = 0

    @Published var inCall = false
    @Published var voiceActive = false
    @Published private(set) var hasAPIKey: Bool = ModelCredentials.hasAPIKey
    @Published private(set) var hasLocalSavedAPIKey: Bool = ModelCredentials.hasLocalSavedKey
    @Published private(set) var apiKeyStatusText: String = ModelCredentials.statusSummary
    private var callObserver: AnyCancellable?
    private var voiceActiveObserver: AnyCancellable?
    let voice = VoiceBridge()

    func refreshAPIKeyStatus() {
        hasAPIKey = ModelCredentials.hasAPIKey
        hasLocalSavedAPIKey = ModelCredentials.hasLocalSavedKey
        apiKeyStatusText = ModelCredentials.statusSummary
    }

    @discardableResult
    func saveDeepSeekAPIKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "请输入有效的 DeepSeek API Key" }
        do {
            try ModelCredentials.saveLocalAPIKey(trimmed)
            refreshAPIKeyStatus()
            voice.restartAfterCredentialUpdate()
            return nil
        } catch {
            return "保存失败：\(error.localizedDescription)"
        }
    }

    func clearSavedAPIKey() {
        try? ModelCredentials.clearLocalAPIKey()
        refreshAPIKeyStatus()
    }
    func voiceFloor(_ occupied: Bool) { engine.voiceOccupied = occupied }
    func warmupNetwork() {
        engine.warmupConnections()
        if target == .phone { phoneEngine.warmupConnections() }
    }
    func waitForPreviousRun() async { await activeTask?.value }
    func prepareVoicePrePlan(specID: String, goal: String, guide: Bool) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard target == .mac, !trimmed.isEmpty, !isWorking, !SpeculativeRiskClassifier.isHighRiskGoal(trimmed) else { return }
        let targetMode: AgentMode = guide ? .guide : .act
        let config = EngineConfig(
            policy: TaskPolicy(
                mode: targetMode,
                decisionMode: decisionMode,
                reflectMode: reflectMode,
                useComputerMemory: useComputerMemory,
                maxSteps: maxSteps
            ),
            capture: MacCaptureSettings(
                changeRatioThreshold: max(0.005, changeThresholdPercent / 100.0),
                captureScope: captureScope,
                lastExternalPID: lastExternalPID
            )
        )
        let priorContext = conversation.turns.isEmpty ? nil : conversation.priorContextPreview()
        let startingThread = conversationTurns.isEmpty ? ContextThread(contextWindow: 128_000) : sharedContextThread
        engine.prepareSpeculativePlan(
            specID: specID,
            goal: trimmed,
            apiKey: ModelCredentials.apiKey,
            config: config,
            priorConversationContext: priorContext,
            startingThread: startingThread
        )
    }

    func cancelVoicePrePlan(specID: String?, reason: String) {
        engine.cancelSpeculativePrePlan(specID: specID, reason: reason)
    }

    func submitVoice(_ goal: String, guide: Bool, specID: String? = nil) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if LocalCommand.isStop(trimmed) {
            engine.cancelSpeculativePrePlan(specID: nil, reason: "voice_stop")
            stop(reason: "已根据语音指令停止")
            return
        }
        compact = false
        mode = guide ? .guide : .act
        if isWorking {
            submitGoal(trimmed, keepConversation: true, specID: specID)
        } else {
            promptText = trimmed
            submitGoal(trimmed, keepConversation: !conversationTurns.isEmpty, specID: specID)
        }
    }

    struct ExternalMCPTaskResult: Sendable {
        let ok: Bool
        let phase: String
        let message: String
        let steps: Int
        let durationMs: Int
        let tokens: Int
        let stepSummaries: [String]
        let errorCode: String?
    }

    /// Runs a closed-loop desktop task triggered by an external MCP agent (e.g. WorkBuddy, Claude Code),
    /// surfacing progress & one-click abort in the OhMyDive HUD while returning a concise final result.
    func runExternalMCPTask(
        goal: String,
        clientName: String,
        maxSteps: Int?,
        continueConversation: Bool = false
    ) async -> ExternalMCPTaskResult {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ExternalMCPTaskResult(
                ok: false, phase: "failed", message: "任务指令为空",
                steps: 0, durationMs: 0, tokens: 0, stepSummaries: [], errorCode: "invalid_arguments"
            )
        }
        guard !isWorking else {
            return ExternalMCPTaskResult(
                ok: false, phase: "failed", message: "OhMyDive 当前正在执行其他任务",
                steps: 0, durationMs: 0, tokens: 0, stepSummaries: [], errorCode: "task_busy"
            )
        }

        // External tasks always work on the Mac.
        let continueConversation = continueConversation && target == .mac
        if !continueConversation {
            conversation.reset()
            conversationTurns = []
            sharedContextThread = ContextThread(contextWindow: 128_000)
        }

        let t0 = Date()
        showSettings = false
        showHistory = false
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        refreshPermissions()
        mode = .act
        let shortClient = clientName.split(separator: "/").first.map(String.init) ?? clientName
        taskTitle = "[\(shortClient)] \(trimmed)"

        let plan = conversation.beginTurn(
            goal: trimmed,
            mode: .act,
            wasWorking: false
        )
        conversationTurns = conversation.turns
        let runGen = plan.generation
        activeTaskGeneration = runGen

        guard let taskID = state.start(maxSteps: maxSteps ?? 0, message: "收到 \(shortClient) 任务，正在准备…") else {
            return ExternalMCPTaskResult(
                ok: false, phase: "failed", message: "无法启动任务状态机",
                steps: 0, durationMs: 0, tokens: 0, stepSummaries: [], errorCode: "task_busy"
            )
        }

        taskLogger = nil
        let config = EngineConfig(
            policy: TaskPolicy(
                mode: .act,
                decisionMode: decisionMode,
                reflectMode: reflectMode,
                useComputerMemory: useComputerMemory,
                maxSteps: maxSteps
            ),
            capture: MacCaptureSettings(
                changeRatioThreshold: max(0.005, changeThresholdPercent / 100.0),
                captureScope: captureScope,
                lastExternalPID: lastExternalPID
            )
        )
        let startingThread = continueConversation ? sharedContextThread : ContextThread(contextWindow: 128_000)

        let runner = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskGeneration == runGen {
                    let finalStatus: ConversationTurnStatus
                    switch self.state.phase {
                    case .completed: finalStatus = .completed
                    case .interrupted, .suspended: finalStatus = .interrupted
                    default: finalStatus = .failed
                    }
                    self.conversation.finishTurn(
                        generation: runGen,
                        status: finalStatus,
                        outcome: self.state.message,
                        executedActions: self.state.history.map(\.summary)
                    )
                    self.conversationTurns = self.conversation.turns
                    self.activeTask = nil
                    self.voice.syncDesktopActive(false)
                    self.resolvePendingContinuationsOnStop()
                    self.refreshMemory()
                    self.handleTaskFinished()
                }
            }
            self.voice.syncDesktopActive(true)
            do {
                let logger = RunLogger(fileURL: RunLogger.defaultLogURL())
                self.taskLogger = logger
                try await engine.run(
                    goal: trimmed,
                    apiKey: ModelCredentials.apiKey,
                    config: config,
                    priorConversationContext: plan.priorContextForModel,
                    initialContextThread: startingThread,
                    onContextThreadUpdate: { [weak self] updated in
                        guard let self, self.activeTaskGeneration == runGen else { return }
                        self.sharedContextThread = updated
                    },
                    logger: logger,
                    emit: { [weak self] event in
                        guard let self, self.activeTaskGeneration == runGen, self.state.activeID == taskID else { return }
                        self.state.receive(event, from: taskID)
                    },
                    setCompact: { [weak self] folded in
                        guard let self, self.activeTaskGeneration == runGen else { return }
                        self.compact = folded
                    },
                    confirm: { [weak self] _ in
                        guard let self else { return false }
                        self.compact = false
                        return await withTaskCancellationHandler {
                            await withCheckedContinuation { cont in
                                if Task.isCancelled {
                                    cont.resume(returning: false)
                                } else {
                                    self.confirmationContinuation = cont
                                }
                            }
                        } onCancel: {
                            Task { @MainActor in self.rejectPendingAction() }
                        }
                    },
                    waitForGuideAdvance: { [weak self] in
                        guard let self else { return }
                        await withTaskCancellationHandler {
                            await withCheckedContinuation { cont in
                                if Task.isCancelled { cont.resume() }
                                else { self.guideAdvanceContinuation = cont }
                            }
                        } onCancel: {
                            Task { @MainActor in self.advanceGuideStep() }
                        }
                    },
                    onTakeover: { [weak self] reason in
                        guard let self, self.activeTaskGeneration == runGen else { return }
                        self.stop(reason: reason)
                    }
                )
            } catch is CancellationError {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("INTERRUPTED MCP 任务已停止")
                state.receive(.interrupted("任务已停止"), from: taskID)
            } catch let interrupt as UserInterruption {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("INTERRUPTED \(interrupt.localizedDescription)")
                state.receive(.interrupted(interrupt.localizedDescription), from: taskID)
            } catch {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("FAILED \(error.localizedDescription)")
                state.receive(.failed(error.localizedDescription), from: taskID)
            }
        }
        activeTask = runner
        await runner.value

        let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
        let phaseStr: String
        let errCode: String?
        if activeTaskGeneration != runGen {
            phaseStr = "interrupted"
            errCode = "superseded"
        } else {
            switch state.phase {
            case .completed: phaseStr = "completed"; errCode = nil
            case .suspended: phaseStr = "suspended"; errCode = "progress_stalled"
            case .interrupted: phaseStr = "interrupted"; errCode = "interrupted"
            default: phaseStr = "failed"; errCode = "task_failed"
            }
        }
        return ExternalMCPTaskResult(
            ok: activeTaskGeneration == runGen && state.phase == .completed,
            phase: phaseStr,
            message: state.message,
            steps: state.history.count,
            durationMs: elapsed,
            tokens: state.totalTokens,
            stepSummaries: state.history.map(\.summary),
            errorCode: errCode
        )
    }

    let memory: ComputerMemory
    private let overlay: ScreenOverlay
    private let engine: AgentEngine
    private var activeTask: Task<Void, Never>?
    private var compactResultDismissTask: Task<Void, Never>?
    private var compactResultHovering = false
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var guideAdvanceContinuation: CheckedContinuation<Void, Never>?
    private var workspaceObserver: NSObjectProtocol?

    var isWorking: Bool { activeTask != nil || state.isActive }

    var selectedWindowLabel: String {
        if target == .phone {
            let name = phone.status.device?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "操作 iPhone" : "iPhone · \(name)"
        }
        switch captureScope {
        case .auto:
            return availableDisplays.count > 1 ? "自动跟随·多屏" : "自动跟随前台"
        case .display(let id):
            if let d = availableDisplays.first(where: { $0.id == id }) {
                return "屏幕 \(d.index) · \(d.spatialLabel)"
            }
            return "锁定屏幕"
        case .window(let id):
            if let win = availableWindows.first(where: { $0.id == id }) {
                return win.displayLabel
            }
            return "自动跟随前台"
        }
    }

    init(overlay: ScreenOverlay, takeover: TakeoverMonitor) {
        let mem = ComputerMemory(storageURL: ComputerMemory.defaultStorageURL())
        self.memory = mem
        self.overlay = overlay
        self.engine = AgentEngine(overlay: overlay, takeover: takeover, memory: mem)
        refreshPermissions()
        refreshMemory()
        observeExternalApps()
        voice.bind(self)
        callObserver = voice.model.$calling.removeDuplicates().sink { [weak self] in self?.inCall = $0 }
        voiceActiveObserver = Publishers.CombineLatest4(
            voice.model.$calling,
            voice.model.$connecting,
            voice.model.$requesting,
            voice.model.$autoCall
        )
        .map { $0 || $1 || $2 || $3 }
        .removeDuplicates()
        .sink { [weak self] in self?.voiceActive = $0 }
        engine.warmupConnections()
    }

    deinit {
        permissionWatch?.cancel()
        compactResultDismissTask?.cancel()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    private func observeExternalApps() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            lastExternalPID = front.processIdentifier
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != myPID else { return }
            Task { @MainActor in
                guard let self else { return }
                self.lastExternalPID = app.processIdentifier
                self.recordPassiveSwitch(app: app)
            }
        }
    }

    private func recordPassiveSwitch(app: NSRunningApplication) {
        guard useComputerMemory, !isWorking, AXIsProcessTrusted() else { return }
        let pid = app.processIdentifier
        let appName = app.localizedName ?? app.bundleIdentifier ?? ""
        guard !appName.isEmpty else { return }
        let mem = memory
        Task { [weak self] in
            let recorded = await Task.detached(priority: .utility) { () -> Bool in
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(axApp, 0.10)
                var title = ""
                if let focused = AccessibilityReader.readAttribute(axApp, kAXFocusedWindowAttribute),
                   CFGetTypeID(focused) == AXUIElementGetTypeID() {
                    title = (AccessibilityReader.readAttribute(focused as! AXUIElement, kAXTitleAttribute) as? String) ?? ""
                }
                let snap = AccessibilityReader.snapshot(pid: pid, fallbackRect: .zero, maxElements: 16, budgetMs: 90)
                return mem.record(appName: appName, windowTitle: title, visibleText: snap.visibleTextSummary)
            }.value
            if recorded {
                self?.refreshMemory()
            }
        }
    }

    func refreshMemory() {
        memoryCount = memory.count
        recentMemories = memory.recent(limit: 5)
    }

    func clearMemory() {
        memory.clear()
        refreshMemory()
    }

    var requiredPermissions: [PermissionNeed] {
        // The iPhone window asks for what the phone needs.
        if target == .phone { return [] }
        return mode == .act ? [.accessibility, .screenRecording] : [.screenRecording]
    }

    func isGranted(_ need: PermissionNeed) -> Bool {
        switch need {
        case .accessibility: return accessibilityTrusted
        case .screenRecording: return screenRecordingAllowed
        }
    }

    var missingPermissions: [PermissionNeed] {
        requiredPermissions.filter { !isGranted($0) }
    }

    var grantedPermissionCount: Int {
        requiredPermissions.count - missingPermissions.count
    }

    var shouldShowPermissionCard: Bool {
        !showSettings && !isWorking && !missingPermissions.isEmpty && !permissionReminderDismissed
    }

    var shouldShowRestartBanner: Bool {
        !showSettings && !isWorking && missingPermissions.isEmpty && screenRecordingNeedsRestart
    }

    func refreshPermissions() {
        let ax = AXIsProcessTrusted()
        let sr = CGPreflightScreenCaptureAccess()
        if sr && !screenRecordingAllowed {
            screenRecordingNeedsRestart = true
        }
        accessibilityTrusted = ax
        screenRecordingAllowed = sr
        let missing = Set(missingPermissions)
        if !missing.isEmpty && !missing.isSubset(of: lastMissingPermissions) {
            permissionReminderDismissed = false
        }
        lastMissingPermissions = missing
        if missing.isEmpty {
            permissionDragHint = nil
            stopPermissionWatch()
        }
    }

    func openPermissionSettings(_ need: PermissionNeed) {
        if let url = need.settingsURL {
            NSWorkspace.shared.open(url)
        }
        permissionDragHint = "已打开「\(need.title)」设置，按住左侧图标直接拖进列表即可"
        refreshPermissions()
        startPermissionWatch()
    }

    func requestPermission(_ need: PermissionNeed) {
        openPermissionSettings(need)
    }

    func handlePermissionDragStarted() {
        permissionDragHint = "松手放入「系统设置」列表即可添加授权"
        startPermissionWatch()
    }

    func handlePermissionDragEnded(succeeded: Bool) {
        refreshPermissions()
        startPermissionWatch()
        if !screenRecordingAllowed {
            draggedAppForPermission = true
            permissionDragHint = "拖入「屏幕与系统音频录制」后，点击「重启生效」即可完成授权"
        } else if !accessibilityTrusted {
            permissionDragHint = "已拖入系统设置，正在自动检测辅助功能授权状态…"
        } else {
            permissionDragHint = nil
        }
    }

    func handlePermissionTileTap() {
        let preferred: PermissionNeed = !screenRecordingAllowed ? .screenRecording : (missingPermissions.first ?? .screenRecording)
        openPermissionSettings(preferred)
    }

    func revealAppInFinder() {
        if let url = draggableAppURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
        }
    }

    func dismissPermissionReminder() {
        permissionReminderDismissed = true
    }

    private func startPermissionWatch() {
        guard permissionWatch == nil, !missingPermissions.isEmpty else { return }
        permissionWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard let self, !Task.isCancelled else { break }
                self.refreshPermissions()
                if self.missingPermissions.isEmpty { break }
            }
            self?.permissionWatch = nil
        }
    }

    private func stopPermissionWatch() {
        permissionWatch?.cancel()
        permissionWatch = nil
    }

    func restartApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            NSApp.terminate(nil)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        if let envKey = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            config.environment = ["DEEPSEEK_API_KEY": envKey]
        }
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func refreshWindows() {
        guard CGPreflightScreenCaptureAccess() else {
            availableDisplays = []
            availableWindows = []
            return
        }
        Task {
            if let snapshot = try? await WindowLocator.listDisplaysAndWindows() {
                availableDisplays = snapshot.displays
                availableWindows = snapshot.windows
                switch captureScope {
                case .window(let locked) where !snapshot.windows.contains(where: { $0.id == locked }):
                    captureScope = .auto
                case .display(let locked) where !snapshot.displays.contains(where: { $0.id == locked }):
                    captureScope = .auto
                default:
                    break
                }
            }
        }
    }

    func resetToComposer(clearText: Bool = false) {
        guard !isWorking else { return }
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        state.reset()
        showHistory = false
        if clearText {
            promptText = ""
            followUpText = ""
        }
    }

    private func makeContextThread() -> ContextThread {
        target == .phone ? PhonePrompt.makeContextThread() : ContextThread(contextWindow: 128_000)
    }

    /// Starts a fresh multi-turn conversation: stops any active task + in-flight LLM, clears
    /// conversation history and persisted LLM ContextThread, and returns to the idle composer.
    func startNewConversation(clearText: Bool = true) {
        if isWorking {
            stop(reason: "已开启新对话，旧任务已停止", expandPanel: false)
        }
        conversation.reset()
        conversationTurns = []
        activeTaskGeneration = conversation.generation
        sharedContextThread = makeContextThread()
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        state.reset()
        showHistory = false
        if clearText {
            promptText = ""
            followUpText = ""
        }
    }

    func expandCompactResult() {
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        compact = false
    }

    func dismissCompactResult(resetState: Bool = true) {
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        if resetState && !isWorking {
            state.reset()
            showHistory = false
        }
    }

    func setCompactResultHovering(_ hovering: Bool) {
        compactResultHovering = hovering
        guard compact && compactResultVisible && state.phase == .completed else { return }
        if hovering {
            compactResultDismissTask?.cancel()
            compactResultDismissTask = nil
        } else {
            scheduleCompactResultAutoDismiss(afterSeconds: 2.0)
        }
    }

    private func scheduleCompactResultAutoDismiss(afterSeconds seconds: Double) {
        compactResultDismissTask?.cancel()
        compactResultDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard let self, !Task.isCancelled else { return }
            guard self.compact, self.compactResultVisible, !self.compactResultHovering,
                  self.state.phase == .completed, !self.isWorking else { return }
            self.dismissCompactResult(resetState: true)
        }
    }

    private func handleTaskFinished() {
        guard !state.isActive, state.hasResult else { return }
        let succeeded = (state.phase == .completed)

        if playCompletionSound {
            CompletionSound.play(success: succeeded)
        }
        // The mark is at the cursor of the Mac, which a task on the phone never moved.
        if succeeded, target == .mac {
            overlay.showCompletionCheckmark()
        }

        if compact {
            if state.phase == .suspended {
                // Watchdog called for human intervention: expand panel so the user sees the reason
                // and can click "继续执行" or enter guidance right away.
                compactResultVisible = false
                compact = false
            } else {
                // Option A: stay in the compact top Dynamic Island as a sleek result capsule
                // instead of exploding the 560×300 panel over the workspace.
                compactResultVisible = true
                if succeeded && !compactResultHovering {
                    scheduleCompactResultAutoDismiss(afterSeconds: 4.5)
                }
            }
        }
    }

    /// Copies the current task's timestamped JSONL lines from the unified `ohmydive.jsonl` log.
    func copyAITrace() -> Bool {
        let logURL = taskLogger?.currentTrace?.url ?? ExecutionTrace.defaultLogURL()
        let content: String?
        if let trace = taskLogger?.currentTrace, !trace.writeFailed, let url = trace.url {
            content = ExecutionTrace.extractRunLines(from: url, runID: trace.runID)
        } else {
            content = ExecutionTrace.readRecentLines(from: logURL, limit: 200)
        }
        guard let content, !content.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(content, forType: .string)
    }

    /// Copies the recent unified AI log timeline (across tasks) from `ohmydive.jsonl`.
    func copyRecentAITrace(limit: Int = 200) -> Bool {
        let logURL = taskLogger?.currentTrace?.url ?? ExecutionTrace.defaultLogURL()
        guard let content = ExecutionTrace.readRecentLines(from: logURL, limit: limit),
              !content.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(content, forType: .string)
    }

    /// Reveals the unified `ohmydive.jsonl` log file (or its parent directory) in Finder.
    func revealAITraceInFinder() {
        let logURL = ExecutionTrace.defaultLogURL()
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        } else {
            let dir = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
    }

    /// Copies the structured execution trajectory (plus raw `last-run.log` if present)
    /// to the system clipboard for easy debugging and reproduction.
    func copyExecutionTrace() {
        var lines: [String] = []
        lines.append("=== OhMyDive 执行轨迹 ===")
        lines.append("目标：\(taskTitle)")
        lines.append("模式：\(mode.rawValue) | 策略：\(decisionMode.rawValue) | 后台校验：\(reflectMode.rawValue)")
        lines.append("结果：\(state.message)")
        if let board = state.progressBoard, !board.compactBanner.isEmpty {
            lines.append("进度板：\(board.compactBanner)")
        }
        if !state.timing.summaryLine.isEmpty {
            lines.append("耗时：\(state.timing.summaryLine)")
        }
        if state.totalTokens > 0 {
            lines.append("Tokens：\(state.totalTokens)")
        }
        if !state.history.isEmpty {
            lines.append("")
            lines.append("--- 步骤轨迹 (\(state.history.count)) ---")
            for item in state.history {
                var meta: [String] = []
                if let path = item.path { meta.append(path.rawValue) }
                if let ms = item.latencyMs, ms > 0 { meta.append("决策\(ms)ms") }
                if let w = item.waitMs, let e = item.executeMs, (w > 0 || e > 0) {
                    meta.append("等\(w)/执\(e)ms")
                }
                let metaPart = meta.isEmpty ? "" : " [\(meta.joined(separator: " · "))]"
                let thoughtPart = (!item.thought.isEmpty && item.thought != item.summary) ? " — \(item.thought)" : ""
                lines.append("#\(item.index) \(item.summary)\(metaPart)\(thoughtPart)")
            }
        }
        let logURL = RunLogger.defaultLogURL()
        if let rawLog = try? String(contentsOf: logURL, encoding: .utf8),
           !rawLog.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("--- 原始运行日志 ---")
            lines.append(rawLog.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
    }

    func submit() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if LocalCommand.isStop(trimmed) {
            stop()
            promptText = ""
            return
        }
        submitGoal(trimmed, keepConversation: !conversationTurns.isEmpty)
    }

    /// Submits a multi-turn follow-up or mid-task modification from the inline bar.
    /// If a task is currently running, immediately aborts it and its in-flight LLM requests,
    /// then starts the new instruction with full prior context.
    func submitFollowUp() {
        let trimmed = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        followUpText = ""

        if LocalCommand.isStop(trimmed) {
            stop(reason: "已按指令停止当前任务")
            return
        }
        promptText = trimmed
        submitGoal(trimmed, keepConversation: true)
    }

    /// Resumes a task suspended by the progress watchdog while keeping the pinned progress board
    /// and conversation context intact.
    func resumeSuspendedTask() {
        guard !isWorking else { return }
        let baseGoal = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resumePrompt = baseGoal.isEmpty
            ? "我已处理当前界面问题，请基于最新画面和置顶进度板继续完成任务"
            : "我已处理当前界面问题，请基于最新画面和置顶进度板继续完成原目标：\(baseGoal)"
        submitGoal(resumePrompt, keepConversation: true)
    }

    private func submitGoal(_ trimmed: String, keepConversation: Bool, specID: String? = nil) {
        if specID == nil {
            engine.cancelSpeculativePrePlan(specID: nil, reason: "manual_submit")
        }
        let wasWorking = isWorking
        let previousTask = activeTask
        let previousActions = state.history.map(\.summary)
        let previousMessage = state.message

        if !keepConversation && !wasWorking {
            conversation.reset()
            sharedContextThread = makeContextThread()
        }

        if wasWorking {
            // 1. Immediately abort all in-flight LLM HTTP/SSE & slow-reflection requests.
            engine.cancelInFlightLLM(reason: "mid_task_modify")
            phoneEngine.cancelInFlightLLM(reason: "mid_task_modify")
            // 2. Unblock any pending confirmation/guide continuations and cancel the old Task.
            resolvePendingContinuationsOnStop()
            if let oldID = state.activeID {
                state.receive(.interrupted("中途修改任务，已停止旧任务"), from: oldID)
            }
            previousTask?.cancel()
            activeTask = nil
        }

        let plan = conversation.beginTurn(
            goal: trimmed,
            mode: mode,
            wasWorking: wasWorking,
            previousActions: previousActions,
            previousMessage: previousMessage
        )
        conversationTurns = conversation.turns
        let runGen = plan.generation
        activeTaskGeneration = runGen

        showSettings = false
        showHistory = false
        compactResultDismissTask?.cancel()
        compactResultDismissTask = nil
        compactResultVisible = false
        refreshPermissions()
        taskTitle = trimmed
        if target == .phone && ((mode == .act && !phone.status.canTouch) || (mode == .guide && !phone.status.hasPicture)) {
            focusPhoneWindow()
        }

        let startMessage = plan.turn.kind == .steer
            ? "已停掉旧任务，正切换到新指令…"
            : (plan.turn.kind == .followUp ? "正在结合前文继续执行（第 \(plan.turn.index) 轮）…" : "正在准备任务…")
        guard let taskID = state.start(maxSteps: maxSteps ?? 0, message: startMessage) else { return }
        taskLogger = nil

        let config = EngineConfig(
            policy: TaskPolicy(
                mode: mode,
                decisionMode: decisionMode,
                reflectMode: reflectMode,
                useComputerMemory: useComputerMemory,
                maxSteps: maxSteps
            ),
            capture: MacCaptureSettings(
                changeRatioThreshold: max(0.005, changeThresholdPercent / 100.0),
                captureScope: captureScope,
                lastExternalPID: lastExternalPID
            )
        )

        activeTask = Task { [weak self] in
            guard let self else { return }
            if let previousTask {
                // Wait for the cancelled task's defer (capture stream stop + thread commit) to unwind cleanly
                // before opening a new ScreenChangeStream. Because in-flight LLM tasks are already aborted,
                // this settles in ~10–40ms.
                await previousTask.value
            }
            guard !Task.isCancelled, self.activeTaskGeneration == runGen else { return }

            let startingThread = keepConversation ? self.sharedContextThread : self.makeContextThread()

            defer {
                if self.activeTaskGeneration == runGen {
                    let finalStatus: ConversationTurnStatus
                    switch self.state.phase {
                    case .completed: finalStatus = .completed
                    case .interrupted, .suspended: finalStatus = .interrupted
                    default: finalStatus = .failed
                    }
                    self.conversation.finishTurn(
                        generation: runGen,
                        status: finalStatus,
                        outcome: self.state.message,
                        executedActions: self.state.history.map(\.summary)
                    )
                    self.conversationTurns = self.conversation.turns
                    self.voice.finish(self.state.message)
                    self.voice.syncDesktopActive(false)
                    self.activeTask = nil
                    self.resolvePendingContinuationsOnStop()
                    self.refreshMemory()
                    self.handleTaskFinished()
                }
            }
            self.voice.syncDesktopActive(true)

            do {
                if self.target == .phone {
                    try await self.runOnPhone(goal: trimmed, priorContext: plan.priorContextForModel, thread: startingThread,
                                              taskID: taskID, generation: runGen)
                    return
                }
                let logger = RunLogger(fileURL: Conversation.replayPath == nil ? RunLogger.defaultLogURL() : nil)
                self.taskLogger = logger
                try await engine.run(
                    goal: trimmed,
                    apiKey: ModelCredentials.apiKey,
                    config: config,
                    priorConversationContext: plan.priorContextForModel,
                    initialContextThread: startingThread,
                    specID: specID,
                    onContextThreadUpdate: { [weak self] updated in
                        guard let self, self.activeTaskGeneration == runGen || self.conversation.turns.contains(where: { $0.generation == runGen }) else { return }
                        self.sharedContextThread = updated
                    },
                    logger: logger,
                    emit: { [weak self] event in
                        guard let self, self.activeTaskGeneration == runGen, self.state.activeID == taskID else { return }
                        self.state.receive(event, from: taskID)
                        switch event {
                        case .guiding, .requestConfirmation, .acting, .observing: self.voice.progress(self.state)
                        default: break
                        }
                    },
                    setCompact: { [weak self] folded in
                        guard let self, self.activeTaskGeneration == runGen else { return }
                        self.compact = folded
                    },
                    confirm: { [weak self] request in
                        guard let self else { return false }
                        self.compact = false
                        return await withTaskCancellationHandler {
                            await withCheckedContinuation { cont in
                                if Task.isCancelled {
                                    cont.resume(returning: false)
                                } else {
                                    self.confirmationContinuation = cont
                                }
                            }
                        } onCancel: {
                            Task { @MainActor in
                                self.rejectPendingAction()
                            }
                        }
                    },
                    waitForGuideAdvance: { [weak self] in
                        guard let self else { return }
                        await withTaskCancellationHandler {
                            await withCheckedContinuation { cont in
                                if Task.isCancelled {
                                    cont.resume()
                                } else {
                                    self.guideAdvanceContinuation = cont
                                }
                            }
                        } onCancel: {
                            Task { @MainActor in
                                self.advanceGuideStep()
                            }
                        }
                    },
                    onTakeover: { [weak self] reason in
                        guard let self, self.activeTaskGeneration == runGen else { return }
                        self.stop(reason: reason)
                    }
                )
            } catch is CancellationError {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("INTERRUPTED 任务已停止")
                state.receive(.interrupted("任务已停止"), from: taskID)
            } catch let interrupt as UserInterruption {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("INTERRUPTED \(interrupt.localizedDescription)")
                state.receive(.interrupted(interrupt.localizedDescription), from: taskID)
            } catch {
                guard self.activeTaskGeneration == runGen else { return }
                RunLogger.appendLine("FAILED \(error.localizedDescription)")
                state.receive(.failed(error.localizedDescription), from: taskID)
            }
        }
    }

    private func runOnPhone(goal: String, priorContext: String?, thread: ContextThread, taskID: UUID, generation: UInt64) async throws {
        let logger = RunLogger(fileURL: RunLogger.defaultLogURL())
        taskLogger = logger
        let trace = logger.startTrace(mode: mode)
        do {
            try await runPhoneSteps(goal: goal, priorContext: priorContext, thread: thread, taskID: taskID,
                                    generation: generation, logger: logger, trace: trace)
            trace.finish()
        } catch {
            let reason = Task.isCancelled ? ExecutionTrace.Reason.cancelled : RunLogger.classify(error)
            trace.finish(reason == .cancelled ? .cancelled : .failed, reason: reason)
            throw error
        }
    }

    private func runPhoneSteps(goal: String, priorContext: String?, thread: ContextThread, taskID: UUID, generation: UInt64,
                               logger: RunLogger, trace: ExecutionTrace) async throws {
        try await phoneEngine.run(
            goal: goal,
            guide: mode == .guide,
            apiKey: ModelCredentials.apiKey,
            maxSteps: maxSteps,
            priorContext: priorContext,
            thread: thread,
            logger: logger,
            callbacks: .init(
                threadChanged: { [weak self] updated in
                    guard let self, self.activeTaskGeneration == generation || self.conversation.turns.contains(where: { $0.generation == generation }) else { return }
                    self.sharedContextThread = updated
                },
                emit: { [weak self] event in
                    trace.observe(event)
                    guard let self, self.activeTaskGeneration == generation, self.state.activeID == taskID else { return }
                    self.state.receive(event, from: taskID)
                    switch event {
                    case .guiding, .requestConfirmation, .acting, .observing: self.voice.progress(self.state)
                    default: break
                    }
                },
                confirm: { [weak self] _ in
                    guard let self else { return false }
                    self.compact = false
                    let approved = await withTaskCancellationHandler {
                        await withCheckedContinuation { cont in
                            if Task.isCancelled { cont.resume(returning: false) } else { self.confirmationContinuation = cont }
                        }
                    } onCancel: {
                        Task { @MainActor in self.rejectPendingAction() }
                    }
                    trace.approval(approved)
                    return approved
                },
                waitForGuideAdvance: { [weak self] in
                    guard let self else { return }
                    self.compact = false
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { cont in
                            if Task.isCancelled { cont.resume() } else { self.guideAdvanceContinuation = cont }
                        }
                    } onCancel: {
                        Task { @MainActor in self.advanceGuideStep() }
                    }
                },
                advanceGuide: { [weak self] in
                    guard let self, self.activeTaskGeneration == generation else { return }
                    self.advanceGuideStep()
                }
            )
        )
    }

    func approvePendingAction() {
        let cont = confirmationContinuation
        confirmationContinuation = nil
        cont?.resume(returning: true)
    }

    func rejectPendingAction() {
        let cont = confirmationContinuation
        confirmationContinuation = nil
        cont?.resume(returning: false)
    }

    func advanceGuideStep() {
        let cont = guideAdvanceContinuation
        guideAdvanceContinuation = nil
        cont?.resume()
    }

    func stop(reason: String = "已停止后续操作，已完成的步骤会保留", expandPanel: Bool = false) {
        engine.cancelSpeculativePrePlan(specID: nil, reason: reason)
        engine.cancelInFlightLLM(reason: reason)
        phoneEngine.cancelInFlightLLM(reason: reason)
        resolvePendingContinuationsOnStop()
        let actions = state.history.map(\.summary)
        if let id = state.activeID {
            state.receive(.interrupted(reason), from: id)
        }
        activeTaskGeneration = conversation.interruptCurrent(reason: reason, executedActions: actions)
        conversationTurns = conversation.turns
        activeTask?.cancel()
        activeTask = nil
        voice.finish(reason)
        voice.syncDesktopActive(false)
        if expandPanel {
            expandCompactResult()
        }
    }

    private func resolvePendingContinuationsOnStop() {
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: false)
        }
        if let cont = guideAdvanceContinuation {
            guideAdvanceContinuation = nil
            cont.resume()
        }
    }
}

/// Subtle macOS system sound cue played on task completion/interruption.
@MainActor
private enum CompletionSound {
    static func play(success: Bool) {
        let name = NSSound.Name(success ? "Glass" : "Tink")
        guard let template = NSSound(named: name),
              let sound = template.copy() as? NSSound else { return }
        sound.volume = success ? 0.30 : 0.25
        sound.play()
    }
}
