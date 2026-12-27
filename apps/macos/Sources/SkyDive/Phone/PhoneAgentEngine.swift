import CoreImage
import DiveCore
import Foundation
import LiveHarness

/// Works on the iPhone: look, decide (streamed SSE with TTFA execution overlap), act, look again.
/// In screen guidance it shows the person where to tap instead.
///
/// Separate from `AgentEngine`, because nothing of the Mac is involved: no windows, no accessibility, no mouse.
@MainActor
final class PhoneAgentEngine {
    struct Callbacks {
        var threadChanged: (ContextThread) -> Void
        var emit: (TaskEvent) -> Void
        var confirm: (ConfirmationRequest) async -> Bool
        /// Until the person says that a step is done.
        var waitForGuideAdvance: () async -> Void
        /// Ends `waitForGuideAdvance` from here.
        var advanceGuide: () -> Void
    }

    /// The phone looks the same as before for this many steps in a row.
    private static let stepsToRethink = 3
    private static let stepsToStop = 6
    /// Less is a blinking cursor or a progress ring.
    private static let visibleChange = 0.006
    /// Virtually pixel-identical screen (allows zero-ms OCR reuse & duplicate screenshot skip).
    private static let identicalThreshold = 0.0025

    private enum SettleMode {
        /// Step 1 or after an explicit `wait(ms)`: grab the live frame immediately (0 ms sleep).
        case immediate
        /// Wait dynamically for the action to visibly take effect, then settle cleanly.
        case afterAction(baseline: PhonePictureGrid, maxWaitMs: Int, noChangeCapMs: Int)
        /// Short focus settle between chained `tap` and `type` (waiting for keyboard/input focus).
        case focusField(baseline: PhonePictureGrid)
    }

    private struct CachedCapture {
        let sequence: UInt64
        let grid: PhonePictureGrid
        let text: PhoneScreenText
        let jpeg: Data
    }

    private struct View {
        let frame: PhoneFrames.Frame
        let grid: PhonePictureGrid
        let text: PhoneScreenText
        let jpeg: Data
        let humanInputs: Int
    }

    private enum Ending {
        /// With what the model should know about it.
        case next(String)
        case takenOver
        case finished(TaskEvent)
    }

    private struct StepOutcome {
        let actions: [PhoneAction]
        let thought: String
        let tokens: Int
        let ending: Ending
        let ttfaMs: Int
        let executeMs: Int
        let nextSettle: SettleMode
    }

    private let phone: PhoneSession
    private let transport = PlannerTransport()
    private var cachedCapture: CachedCapture?

    init(phone: PhoneSession) {
        self.phone = phone
    }

    func warmupConnections(force: Bool = false) {
        transport.warmupConnections(force: force)
    }

    func cancelInFlightLLM(reason: String) {
        transport.cancel(reason: reason)
    }

    func run(goal: String, guide: Bool, apiKey: String, maxSteps: Int?, priorContext: String?,
             thread startingThread: ContextThread, logger: RunLogger, callbacks: Callbacks) async throws {
        guard !apiKey.isEmpty else { throw Failure("请先在右上角「设置」中配置 DeepSeek API Key，或设置 DEEPSEEK_API_KEY 环境变量") }
        let awake = PowerAssertionGuard(reason: "OhMyDive 正在操作 iPhone")
        awake.acquire()
        defer { awake.release() }

        transport.warmupConnections()
        try await waitForPhone(guide: guide, callbacks)
        if !guide { phone.beginAgent() }
        defer { phone.endAgent() }
        logger.log("PHONE_TASK mode=\(guide ? "guide" : "act")")

        var thread = startingThread
        var opening = "用户目标：\(goal)"
        if let priorContext, !priorContext.isEmpty { opening = "之前的对话：\n\(priorContext)\n\n\(opening)" }
        thread.appendInstruction(opening)
        defer { callbacks.threadChanged(thread) }

        var timing = TimingSummary()
        let began = monotonicMs()
        var step = 0
        var still = 0
        var note: String?
        var before: PhonePictureGrid?
        var nextSettle: SettleMode = .immediate

        while maxSteps.map({ step < $0 }) ?? true {
            try Task.checkCancellation()
            step += 1
            let started = monotonicMs()
            callbacks.emit(.observing(note == nil ? "正在查看 iPhone 画面…" : "正在确认操作结果…", appName: "iPhone"))
            if !guide { try await phone.waitForQuiet() }
            let view = try await look(settle: nextSettle)
            let looked = monotonicMs()

            var frameChange = 1.0
            if let before {
                frameChange = view.grid.change(since: before)
                let moved = frameChange >= Self.visibleChange
                still = moved ? 0 : still + 1
                note = (note ?? "") + (moved ? "画面有变化。" : "画面没有变化。")
            }
            if still >= Self.stepsToStop {
                return callbacks.emit(.suspended("连续 \(still) 步 iPhone 画面都没有变化，已暂停。请看看手机停在哪里，处理后可以继续。"))
            }
            if still >= Self.stepsToRethink {
                note = (note ?? "") + "已经连续 \(still) 步没有变化，刚才的办法行不通，请换一种做法。"
            }

            // Skip re-uploading an identical JPEG on the first unchanged step (saves ~800 visual tokens + upload).
            let omitDuplicateScreenshot = (!guide && before != nil && frameChange < Self.identicalThreshold && still == 1)

            callbacks.emit(.thinking(.fast, "正在决定下一步…"))
            let outcome = try await decideAndRun(
                thread: &thread,
                view: view,
                note: note,
                omitScreenshot: omitDuplicateScreenshot,
                step: step,
                maxSteps: maxSteps ?? 0,
                guide: guide,
                apiKey: apiKey,
                logger: logger,
                callbacks: callbacks
            )
            callbacks.threadChanged(thread)
            let finished = monotonicMs()

            note = nil
            before = view.grid
            nextSettle = outcome.nextSettle

            if outcome.actions.isEmpty {
                note = "上次的回答里没有可以执行的动作，请严格按格式写一行动作。"
                still += 1
                nextSettle = .immediate
                logger.log("PHONE_STEP \(step) no action")
                continue
            }

            let waitMs = Int(looked - started)
            let totalAfterLook = Int(finished - looked)
            let executeMs = min(totalAfterLook, outcome.executeMs)
            let decideMs = max(0, totalAfterLook - executeMs)
            let summary = outcome.actions.map { $0.summary(on: view.text) }.joined(separator: "，")

            timing.steps = step
            timing.waitMs += waitMs
            timing.decideMs += decideMs
            timing.executeMs += executeMs
            timing.totalMs = Int(finished - began)
            callbacks.emit(.timing(timing))
            // Without the words on the screen, which may be private.
            logger.log("PHONE_STEP \(step) kinds=\(outcome.actions.map(\.kind).joined(separator: "+")) still=\(still) waitMs=\(waitMs) ttfaMs=\(outcome.ttfaMs) decideMs=\(decideMs) execMs=\(executeMs)")

            switch outcome.ending {
            case .finished(let event):
                return callbacks.emit(event)
            case .next(let text):
                note = text
                callbacks.emit(.completedStep(StepRecord(index: step, summary: summary, thought: outcome.thought, path: .fast,
                                                         latencyMs: decideMs, waitMs: waitMs,
                                                         executeMs: executeMs), tokens: outcome.tokens))
            case .takenOver:
                // What the person did is not a step of the agent that failed.
                before = nil
                still = 0
                nextSettle = .immediate
                note = "用户刚才自己操作了手机，之前的计划作废，请按现在的画面继续。"
                callbacks.emit(.observing("你正在操作 iPhone，停下来后 AI 会继续", appName: "iPhone"))
            }
        }
        callbacks.emit(.suspended("已达到 \(maxSteps ?? step) 步上限，任务暂停。"))
    }

    // MARK: Look (Adaptive 2-Phase Settle + Speculative OCR Overlap + Unchanged Cache)

    private func waitForPhone(guide: Bool, _ callbacks: Callbacks) async throws {
        var asked = false
        while !(guide ? phone.status.hasPicture : phone.status.canTouch) {
            if !asked {
                callbacks.emit(.observing("请按 iPhone 窗口里的提示完成连接，连好后会自动开始", appName: "iPhone"))
                asked = true
            }
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    private func look(settle: SettleMode) async throws -> View {
        guard var frame = phone.frames.latest else { throw Failure("没有收到 iPhone 画面") }
        var grid = frame.grid

        var speculativeTask: Task<(text: PhoneScreenText, jpeg: Data), Error>?
        var speculativeSeq: UInt64 = 0
        var speculativeGrid: PhonePictureGrid?
        defer { speculativeTask?.cancel() }

        switch settle {
        case .immediate:
            break

        case .afterAction(let baseline, let maxWaitMs, let noChangeCapMs):
            let startMs = monotonicMs()
            let maxDeadline = startMs + Double(maxWaitMs)
            let noChangeDeadline = startMs + Double(noChangeCapMs)
            var reacted = grid.change(since: baseline) >= Self.visibleChange
            var stableTicks = 0
            var lastSeq = frame.sequence

            while monotonicMs() < maxDeadline {
                try await Task.sleep(for: .milliseconds(50))
                try checkPicture()
                let nowMs = monotonicMs()

                guard let next = phone.frames.latest else { continue }
                if next.sequence != lastSeq {
                    lastSeq = next.sequence
                    let nextGrid = next.grid
                    let delta = nextGrid.change(since: grid)
                    (frame, grid) = (next, nextGrid)
                    if !reacted && grid.change(since: baseline) >= Self.visibleChange {
                        reacted = true
                        stableTicks = 0
                    } else if reacted {
                        if delta < Self.visibleChange {
                            stableTicks += 1
                        } else {
                            stableTicks = 0
                            speculativeTask?.cancel()
                            speculativeTask = nil
                        }
                    }
                } else if reacted {
                    // No new frame arrived during the 50 ms window: screen is steady.
                    stableTicks += 1
                }

                if !reacted && nowMs >= noChangeDeadline {
                    break
                }
                if reacted && stableTicks == 1 && speculativeTask == nil {
                    // Overlap Vision OCR + JPEG encoding with the final 55 ms stability check.
                    let candidate = frame
                    speculativeSeq = candidate.sequence
                    speculativeGrid = grid
                    speculativeTask = Task { try await candidate.wordsAndJPEG() }
                }
                if reacted && stableTicks >= 2 {
                    break
                }
            }

        case .focusField(let baseline):
            let startMs = monotonicMs()
            let deadline = startMs + 240
            var reacted = grid.change(since: baseline) >= Self.visibleChange
            var stableTicks = 0
            var lastSeq = frame.sequence
            while monotonicMs() < deadline {
                try await Task.sleep(for: .milliseconds(45))
                try checkPicture()
                guard let next = phone.frames.latest else { continue }
                if next.sequence != lastSeq {
                    lastSeq = next.sequence
                    let nextGrid = next.grid
                    let delta = nextGrid.change(since: grid)
                    (frame, grid) = (next, nextGrid)
                    if !reacted && grid.change(since: baseline) >= Self.visibleChange {
                        reacted = true
                        stableTicks = 0
                    } else if reacted {
                        if delta < Self.visibleChange {
                            stableTicks += 1
                            if stableTicks >= 2 { break }
                        } else {
                            stableTicks = 0
                        }
                    }
                } else if reacted {
                    stableTicks += 1
                    if stableTicks >= 2 { break }
                }
            }
        }

        let humanInputs = phone.humanInputs

        // 1. Reuse cached OCR + JPEG in 0 ms if the settled screen is pixel-identical.
        if let cached = cachedCapture,
           (cached.sequence == frame.sequence || grid.change(since: cached.grid) < Self.identicalThreshold) {
            return View(frame: frame, grid: grid, text: cached.text, jpeg: cached.jpeg, humanInputs: humanInputs)
        }

        // 2. Reuse speculative OCR + JPEG if it ran on this exact settled frame (saves ~60–110 ms).
        if let specTask = speculativeTask,
           (speculativeSeq == frame.sequence || (speculativeGrid.map { grid.change(since: $0) < Self.identicalThreshold } ?? false)) {
            speculativeTask = nil
            let (text, jpeg) = try await specTask.value
            cachedCapture = CachedCapture(sequence: frame.sequence, grid: grid, text: text, jpeg: jpeg)
            return View(frame: frame, grid: grid, text: text, jpeg: jpeg, humanInputs: humanInputs)
        }

        // 3. Otherwise run scaled Vision OCR + JPEG encoding in parallel off the main thread.
        let (text, jpeg) = try await frame.wordsAndJPEG()
        cachedCapture = CachedCapture(sequence: frame.sequence, grid: grid, text: text, jpeg: jpeg)
        return View(frame: frame, grid: grid, text: text, jpeg: jpeg, humanInputs: humanInputs)
    }

    /// A lost cable ends the task: nobody knows what the phone shows when it is back.
    private func checkPicture() throws {
        guard phone.status.hasPicture else { throw Failure("iPhone 连接断开，任务已停止。重新连接后可以继续。") }
    }

    // MARK: Streamed Decide + TTFA Execution Overlap

    private func decideAndRun(
        thread: inout ContextThread,
        view: View,
        note: String?,
        omitScreenshot: Bool,
        step: Int,
        maxSteps: Int,
        guide: Bool,
        apiKey: String,
        logger: RunLogger,
        callbacks: Callbacks
    ) async throws -> StepOutcome {
        let sysPrompt = guide ? PhonePrompt.guide : PhonePrompt.act
        var head = "第 \(step) 步。" + (note.map { "上一步之后：\($0)" } ?? "")
        if omitScreenshot {
            head += "（画面与上一张截图完全一致，已省去重复传图。）"
        }
        thread.appendState(app: "iPhone", head: head, stateBody: "屏幕文字：\n\(view.text.prompt)")
        if !omitScreenshot {
            thread.appendScreenshot(jpeg: view.jpeg, caption: "iPhone 当前截图")
        }
        let pruneReport = thread.prune(systemPrompt: sysPrompt)
        if pruneReport.prunedCount > 0 {
            thread.compact()
        }
        // Guard callers that pass a default 128K ContextThread from accumulating 10+ screenshots.
        if thread.activeScreenshotCount > 3 {
            thread.dropScreenshots(keeping: 2)
            thread.compact()
        }

        let decideBegan = monotonicMs()
        for attempt in 0..<3 {
            var request = StreamedPlanner.makeStreamRequest(
                body: try PhonePrompt.payload(thread: thread, guide: guide, stream: true),
                apiKey: apiKey
            )
            request.timeoutInterval = 35

            var executedAnyAction = false
            do {
                let (bytes, response) = try await transport.session.bytes(for: request)
                transport.recordActivity()
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 {
                    logger.log("PHONE_MODEL status=\(status) attempt=\(attempt)")
                    if status == 413, thread.shrinkOn413(status: status) != nil {
                        thread.compact()
                        continue
                    }
                    guard status == 429 || status >= 500 else { throw Failure("模型服务返回错误（\(status)）") }
                    try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
                    continue
                }

                var lineBuffer = StreamedPlanner.LineBuffer()
                var builder = PhonePlan.StreamBuilder()
                var rawAssistant = ""
                var totalTokens = 0
                var ttfaMs = 0
                var executeMs = 0
                var currentView = view
                var executedActions: [PhoneAction] = []
                var ending: Ending?
                var nextSettle: SettleMode = .afterAction(baseline: view.grid, maxWaitMs: 850, noChangeCapMs: 260)
                var previousAction: PhoneAction?

                func handleLine(_ rawLine: String) async throws -> Bool {
                    switch builder.push(line: rawLine) {
                    case .thought(let thought):
                        if !thought.isEmpty {
                            callbacks.emit(.thinking(.fast, thought))
                        }
                        return false

                    case .action(let action, let endsChain):
                        if executedActions.isEmpty {
                            ttfaMs = Int(monotonicMs() - decideBegan)
                        }
                        executedActions.append(action)

                        if guide {
                            // Guide mode shows one target after stream finishes (or immediately on first action).
                            return true
                        }

                        executedAnyAction = true
                        let actionStart = monotonicMs()
                        let result = try await executeOne(
                            action,
                            index: executedActions.count - 1,
                            previousAction: previousAction,
                            view: &currentView,
                            thought: builder.thought,
                            step: step,
                            maxSteps: maxSteps,
                            logger: logger,
                            callbacks: callbacks
                        )
                        executeMs += Int(monotonicMs() - actionStart)
                        previousAction = action

                        switch result {
                        case .continueChain(let settle):
                            nextSettle = settle
                            return endsChain
                        case .stop(let stopEnding, let settle):
                            ending = stopEnding
                            nextSettle = settle
                            return true
                        }

                    case .stopChain:
                        return true
                    case .ignore:
                        return false
                    }
                }

                var stopExecuting = false
                for try await rawSSE in bytes.lines {
                    try Task.checkCancellation()
                    switch StreamedPlanner.parseSSELine(rawSSE) {
                    case .delta(let chunk):
                        rawAssistant.append(chunk)
                        if !stopExecuting {
                            for line in lineBuffer.push(chunk) {
                                if try await handleLine(line) {
                                    stopExecuting = true
                                    break
                                }
                            }
                        }
                    case .usage(let pt, let ct):
                        totalTokens = pt + ct
                    case .done:
                        break
                    case .ignore:
                        break
                    }
                    // Break immediately on terminal or human takeover; otherwise drain the tiny tail
                    // (~5–15 ms, usually already buffered while action 1 ran) for exact usage & text.
                    if let ending {
                        switch ending {
                        case .finished, .takenOver:
                            stopExecuting = true
                            break
                        case .next:
                            break
                        }
                    }
                }

                if !stopExecuting, let tail = lineBuffer.flush() {
                    _ = try await handleLine(tail)
                }

                if !rawAssistant.isEmpty {
                    thread.appendAssistantText(rawAssistant)
                }

                if guide, let first = executedActions.first {
                    let guideStart = monotonicMs()
                    let guideEnding = try await show(first, view, step: step, maxSteps: maxSteps, callbacks)
                    executeMs += Int(monotonicMs() - guideStart)
                    return StepOutcome(
                        actions: [first],
                        thought: builder.thought,
                        tokens: totalTokens,
                        ending: guideEnding,
                        ttfaMs: ttfaMs,
                        executeMs: executeMs,
                        nextSettle: .afterAction(baseline: view.grid, maxWaitMs: 850, noChangeCapMs: 260)
                    )
                }

                return StepOutcome(
                    actions: executedActions,
                    thought: builder.thought,
                    tokens: totalTokens,
                    ending: ending ?? .next("已执行。"),
                    ttfaMs: ttfaMs,
                    executeMs: executeMs,
                    nextSettle: nextSettle
                )
            } catch let error as URLError where error.code != .cancelled && !executedAnyAction {
                logger.log("PHONE_MODEL network=\(error.code.rawValue) attempt=\(attempt)")
                try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
            }
        }
        throw Failure("连不上模型服务，请检查网络后重试")
    }

    // MARK: Act (Single-Action Executor with Fast CoreDevice Launch & Smart Mid-Chain Settle)

    private enum ActionStepResult {
        case continueChain(SettleMode)
        case stop(Ending, SettleMode)
    }

    private func executeOne(
        _ action: PhoneAction,
        index: Int,
        previousAction: PhoneAction?,
        view: inout View,
        thought: String,
        step: Int,
        maxSteps: Int,
        logger: RunLogger,
        callbacks: Callbacks
    ) async throws -> ActionStepResult {
        try Task.checkCancellation()
        try checkPicture()

        if index > 0 {
            let humanInputs = view.humanInputs
            guard phone.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }

            switch action {
            case .type:
                // After `tap`, wait dynamically for the keyboard/input focus (~100–220 ms) and check
                // `PhoneRisk` so we never type into a newly revealed password/OTP prompt.
                view = try await look(settle: .focusField(baseline: view.grid))
                guard view.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }
            case .enter:
                if case .type? = previousAction {
                    // Already checked `PhoneRisk` right before `type`, and paste-alert check just finished;
                    // only a brief settle is needed for iOS to commit the pasted text before pressing Enter.
                    try await Task.sleep(for: .milliseconds(60))
                    guard phone.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }
                } else {
                    view = try await look(settle: .focusField(baseline: view.grid))
                    guard view.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }
                }
            case .delete:
                try await Task.sleep(for: .milliseconds(100))
                guard phone.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }
            default:
                view = try await look(settle: .focusField(baseline: view.grid))
                guard view.humanInputs == humanInputs else { return .stop(.takenOver, .immediate) }
            }
        }

        if let risk = PhoneRisk.of(action, on: view.text) {
            if risk.isForPerson {
                let ending = try await handOver(risk.question, step: step, maxSteps: maxSteps, callbacks)
                return .stop(ending, .immediate)
            }
            let label = action.label(on: view.text)
            let request = ConfirmationRequest(action: .wait(ms: 0, reason: risk.question), reason: risk.question,
                                              targetLabel: action.summary(on: view.text))
            callbacks.emit(.requestConfirmation(request))
            guard await callbacks.confirm(request) else {
                try Task.checkCancellation()
                return .stop(.finished(.interrupted("已取消这一步，任务停止")), .immediate)
            }
            callbacks.emit(.resolvedConfirmation)
            // The yes was for this screen. If it is another one by now, look and ask again.
            guard phone.humanInputs == view.humanInputs else { return .stop(.takenOver, .immediate) }
            let now = try await look(settle: .immediate)
            guard now.humanInputs == view.humanInputs else { return .stop(.takenOver, .immediate) }
            guard now.grid.change(since: view.grid) < 0.05, action.label(on: now.text) == label else {
                return .stop(.next("用户同意了，但画面在这期间变了，所以没有执行。请按现在的画面重新决定。"), .immediate)
            }
        }

        let summary = action.summary(on: view.text)
        let preActionGrid = phone.frames.latest?.grid ?? view.grid

        switch action {
        case .done(let text):
            return .stop(.finished(.completed(text.isEmpty ? "任务已完成" : text)), .immediate)
        case .fail(let text):
            return .stop(.finished(.failed(text.isEmpty ? "没能完成任务" : text)), .immediate)
        case .handOver:
            let ending = try await handOver(summary, step: step, maxSteps: maxSteps, callbacks)
            return .stop(ending, .immediate)
        case .wait(let ms):
            callbacks.emit(.acting(step: step, maxSteps: maxSteps, action: summary, thought: thought, path: .fast))
            try await Task.sleep(for: .milliseconds(ms))
            return .continueChain(.immediate)
        case .point:
            return .stop(.next("现在由你操作手机，不要用 point。"), .immediate)
        default:
            callbacks.emit(.acting(step: step, maxSteps: maxSteps, action: summary, thought: thought, path: .fast))
            do {
                if case .open(let name) = action {
                    try await open(name, view.humanInputs, logger: logger)
                    return .continueChain(.afterAction(baseline: preActionGrid, maxWaitMs: 950, noChangeCapMs: 420))
                } else if let input = action.input(on: view.text) {
                    let beforeSeq = phone.frames.currentSequence
                    try await phone.perform(input, after: view.humanInputs)
                    if case .text = input {
                        _ = try await phone.confirmPasteAlertIfShown(
                            after: view.humanInputs,
                            beforeGrid: preActionGrid,
                            beforeSequence: beforeSeq
                        )
                    }
                    return .continueChain(.afterAction(baseline: preActionGrid, maxWaitMs: 850, noChangeCapMs: 260))
                } else {
                    return .stop(.next("这个编号不在当前画面里，没有执行。"), .immediate)
                }
            } catch PhoneAgentError.revoked {
                return .stop(.takenOver, .immediate)
            } catch PhoneAgentError.refused {
                return .stop(.next("手机没有接受这个操作。"), .immediate)
            } catch PhoneAgentError.failed {
                try checkPicture()
                throw Failure("iPhone 触控连接断开，任务已停止。重新连接后可以继续。")
            }
        }
    }

    /// Launches the app directly via CoreDevice (~60–150 ms) when possible, falling back cleanly
    /// to an accelerated frame-diff-gated Spotlight flow if the app cannot be matched directly.
    private func open(_ name: String, _ humanInputs: Int, logger: RunLogger) async throws {
        do {
            try await phone.perform(.openApp(name: name), after: humanInputs)
            logger.log("PHONE_OPEN method=coredevice")
            return
        } catch PhoneAgentError.refused {
            logger.log("PHONE_OPEN method=spotlight_fallback")
        }

        // Accelerated Spotlight fallback: react on real visual change instead of 4x 900 ms blind sleeps.
        let homeBase = phone.frames.latest?.grid
        try await phone.perform(.button(.home), after: humanInputs)
        try await waitForBriefTransition(from: homeBase, minMs: 180, maxMs: 520, humanInputs: humanInputs)

        let spotBase = phone.frames.latest?.grid
        try await phone.perform(.swipe(fromX: 0.5, fromY: 0.35, toX: 0.5, toY: 0.62, ms: 200), after: humanInputs)
        try await waitForBriefTransition(from: spotBase, minMs: 200, maxMs: 550, humanInputs: humanInputs)

        let pasteBase = phone.frames.latest?.grid
        let pasteSeq = phone.frames.currentSequence
        try await phone.perform(.text(name), after: humanInputs)
        _ = try await phone.confirmPasteAlertIfShown(after: humanInputs, beforeGrid: pasteBase, beforeSequence: pasteSeq)
        try await waitForBriefTransition(from: pasteBase, minMs: 220, maxMs: 520, humanInputs: humanInputs)

        try await phone.perform(.key(usage: PhoneAction.Key.enter, times: 1), after: humanInputs)
    }

    /// Waits for a UI transition inside Spotlight fallback without sleeping fixed 900 ms blocks.
    private func waitForBriefTransition(from baseline: PhonePictureGrid?, minMs: Int, maxMs: Int, humanInputs: Int) async throws {
        try await Task.sleep(for: .milliseconds(minMs))
        try Task.checkCancellation()
        guard phone.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
        guard let baseline else { return }

        let deadline = monotonicMs() + Double(max(0, maxMs - minMs))
        var lastGrid = phone.frames.latest?.grid
        var sawChange = lastGrid.map { $0.change(since: baseline) >= Self.visibleChange } ?? false
        var stableTicks = 0
        while monotonicMs() < deadline {
            try await Task.sleep(for: .milliseconds(55))
            try Task.checkCancellation()
            guard phone.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
            guard let nextGrid = phone.frames.latest?.grid else { continue }
            if !sawChange && nextGrid.change(since: baseline) >= Self.visibleChange {
                sawChange = true
                stableTicks = 0
            } else if sawChange, let prev = lastGrid {
                if nextGrid.change(since: prev) < Self.visibleChange {
                    stableTicks += 1
                    if stableTicks >= 2 { return }
                } else {
                    stableTicks = 0
                }
            }
            lastGrid = nextGrid
        }
    }

    /// Something that only the person can do. Whatever they touch meanwhile is what was asked for.
    private func handOver(_ text: String, step: Int, maxSteps: Int, _ callbacks: Callbacks) async throws -> Ending {
        callbacks.emit(.guiding(step: step, maxSteps: maxSteps, instruction: text, path: .fast))
        await callbacks.waitForGuideAdvance()
        try Task.checkCancellation()
        return .next("用户说已经在手机上完成了这一步。")
    }

    // MARK: Guide

    private func show(_ action: PhoneAction, _ view: View, step: Int, maxSteps: Int, _ callbacks: Callbacks) async throws -> Ending {
        switch action {
        case .done(let text): return .finished(.completed(text.isEmpty ? "已完成" : text))
        case .fail(let text): return .finished(.failed(text.isEmpty ? "没能完成" : text))
        case .wait(let ms):
            try await Task.sleep(for: .milliseconds(ms))
            return .next("已等待。")
        case .point(let target, _):
            guard let place = PhoneAction.place(target, on: view.text) else { return .next("这个编号不在当前画面里。") }
            phone.setTarget(place)
        case .handOver:
            break
        default:
            return .next("现在由用户操作，请用 point 或 handover 告诉用户怎么做。")
        }
        defer { phone.setTarget(nil) }

        callbacks.emit(.guiding(step: step, maxSteps: maxSteps, instruction: action.summary(on: view.text), path: .fast))
        let watcher = Task { [weak self] in
            await self?.waitForChange(since: view.grid)
            if !Task.isCancelled { callbacks.advanceGuide() }
        }
        defer { watcher.cancel() }
        await callbacks.waitForGuideAdvance()
        try Task.checkCancellation()
        try checkPicture()
        return .next("用户操作了手机，或点了「已完成，下一步」。")
    }

    /// Another page, not just a pressed button. Also returns when the picture is gone.
    private func waitForChange(since grid: PhonePictureGrid) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(180))
            guard phone.status.hasPicture, let frame = phone.frames.latest else { return }
            if frame.grid.change(since: grid) >= 0.08 { return }
        }
    }
}

extension PhoneAction {
    /// For the log, without anything that is on the phone.
    fileprivate var kind: String { String(describing: self).prefix { $0.isLetter }.lowercased() }
}
