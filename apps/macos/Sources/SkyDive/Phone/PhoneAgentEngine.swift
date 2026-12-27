import CoreImage
import DiveCore
import Foundation
import LiveHarness

/// Works on the iPhone: look, decide, act, look again. In screen guidance it shows the person where to tap instead.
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

    private struct View {
        let frame: PhoneFrames.Frame
        let grid: PhonePictureGrid
        let text: PhoneScreenText
        let humanInputs: Int
    }

    private let phone: PhoneSession
    private let session: URLSession
    private let context = CIContext()

    init(phone: PhoneSession) {
        self.phone = phone
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 40
        session = URLSession(configuration: configuration)
    }

    func run(goal: String, guide: Bool, apiKey: String, maxSteps: Int?, priorContext: String?,
             thread startingThread: ContextThread, logger: RunLogger, callbacks: Callbacks) async throws {
        guard !apiKey.isEmpty else { throw Failure("请先在右上角「设置」中配置 DeepSeek API Key，或设置 DEEPSEEK_API_KEY 环境变量") }
        let awake = PowerAssertionGuard(reason: "OhMyDive 正在操作 iPhone")
        awake.acquire()
        defer { awake.release() }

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

        while maxSteps.map({ step < $0 }) ?? true {
            try Task.checkCancellation()
            step += 1
            let started = monotonicMs()
            callbacks.emit(.observing(note == nil ? "正在查看 iPhone 画面…" : "正在确认操作结果…", appName: "iPhone"))
            if !guide { try await phone.waitForQuiet() }
            let view = try await look()
            let looked = monotonicMs()

            if let before {
                let change = view.grid.change(since: before)
                let moved = change >= Self.visibleChange
                still = moved ? 0 : still + 1
                note = (note ?? "") + (moved ? "画面有变化。" : "画面没有变化。")
            }
            if still >= Self.stepsToStop {
                return callbacks.emit(.suspended("连续 \(still) 步 iPhone 画面都没有变化，已暂停。请看看手机停在哪里，处理后可以继续。"))
            }
            if still >= Self.stepsToRethink {
                note = (note ?? "") + "已经连续 \(still) 步没有变化，刚才的办法行不通，请换一种做法。"
            }

            callbacks.emit(.thinking(.fast, "正在决定下一步…"))
            let (plan, tokens) = try await decide(&thread, view, note, step: step, guide: guide, apiKey: apiKey, logger)
            callbacks.threadChanged(thread)
            let decided = monotonicMs()
            note = nil
            before = view.grid
            guard let first = plan.actions.first else {
                note = "上次的回答里没有可以执行的动作，请严格按格式写一行动作。"
                still += 1
                logger.log("PHONE_STEP \(step) no action")
                continue
            }

            let summary = plan.actions.map { $0.summary(on: view.text) }.joined(separator: "，")
            let ending: Ending
            if guide {
                ending = try await show(first, view, step: step, maxSteps: maxSteps ?? 0, callbacks)
            } else {
                callbacks.emit(.acting(step: step, maxSteps: maxSteps ?? 0, action: summary, thought: plan.thought, path: .fast))
                ending = try await act(plan.actions, view, step: step, maxSteps: maxSteps ?? 0, callbacks)
            }
            let acted = monotonicMs()

            timing.steps = step
            timing.waitMs += Int(looked - started)
            timing.decideMs += Int(decided - looked)
            timing.executeMs += Int(acted - decided)
            timing.totalMs = Int(acted - began)
            callbacks.emit(.timing(timing))
            // Without the words on the screen, which may be private.
            logger.log("PHONE_STEP \(step) kinds=\(plan.actions.map(\.kind).joined(separator: "+")) still=\(still) decideMs=\(Int(decided - looked))")

            switch ending {
            case .finished(let event):
                return callbacks.emit(event)
            case .next(let text):
                note = text
                callbacks.emit(.completedStep(StepRecord(index: step, summary: summary, thought: plan.thought, path: .fast,
                                                         latencyMs: Int(decided - looked), waitMs: Int(looked - started),
                                                         executeMs: Int(acted - decided)), tokens: tokens))
            case .takenOver:
                // What the person did is not a step of the agent that failed.
                before = nil
                still = 0
                note = "用户刚才自己操作了手机，之前的计划作废，请按现在的画面继续。"
                callbacks.emit(.observing("你正在操作 iPhone，停下来后 AI 会继续", appName: "iPhone"))
            }
        }
        callbacks.emit(.suspended("已达到 \(maxSteps ?? step) 步上限，任务暂停。"))
    }

    // MARK: Look

    private func waitForPhone(guide: Bool, _ callbacks: Callbacks) async throws {
        var asked = false
        while !(guide ? phone.status.hasPicture : phone.status.canTouch) {
            if !asked {
                callbacks.emit(.observing("请按 iPhone 窗口里的提示完成连接，连好后会自动开始", appName: "iPhone"))
                asked = true
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Once the picture stands still, or after two seconds: a video never does.
    private func look() async throws -> View {
        let limit = monotonicMs() + 2000
        guard var frame = phone.frames.latest else { throw Failure("没有收到 iPhone 画面") }
        var grid = frame.grid
        while monotonicMs() < limit {
            try await Task.sleep(for: .milliseconds(180))
            try checkPicture()
            guard let next = phone.frames.latest else { continue }
            let nextGrid = next.grid
            let change = nextGrid.change(since: grid)
            (frame, grid) = (next, nextGrid)
            if change < Self.visibleChange { break }
        }
        let humanInputs = phone.humanInputs
        return View(frame: frame, grid: grid, text: try await frame.words(), humanInputs: humanInputs)
    }

    /// A lost cable ends the task: nobody knows what the phone shows when it is back.
    private func checkPicture() throws {
        guard phone.status.hasPicture else { throw Failure("iPhone 连接断开，任务已停止。重新连接后可以继续。") }
    }

    // MARK: Decide

    private func decide(_ thread: inout ContextThread, _ view: View, _ note: String?, step: Int, guide: Bool, apiKey: String,
                        _ logger: RunLogger) async throws -> (PhonePlan, Int) {
        let head = "第 \(step) 步。" + (note.map { "上一步之后：\($0)" } ?? "")
        thread.appendState(app: "iPhone", head: head, stateBody: "屏幕文字：\n\(view.text.prompt)")
        thread.appendScreenshot(jpeg: try view.frame.jpeg(context), caption: "iPhone 当前截图")
        thread.prune(systemPrompt: guide ? PhonePrompt.guide : PhonePrompt.act)

        for attempt in 0..<3 {
            var request = StreamedPlanner.makeStreamRequest(body: try PhonePrompt.payload(thread: thread, guide: guide),
                                                            apiKey: apiKey)
            request.timeoutInterval = 40
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 {
                    let answer = try PhonePrompt.answer(data)
                    thread.appendAssistantText(answer.text)
                    return (PhonePlan.parse(answer.text), answer.tokens)
                }
                logger.log("PHONE_MODEL status=\(status) attempt=\(attempt)")
                if status == 413, thread.shrinkOn413(status: status) != nil { continue }
                guard status == 429 || status >= 500 else { throw Failure("模型服务返回错误（\(status)）") }
            } catch let error as URLError where error.code != .cancelled {
                logger.log("PHONE_MODEL network=\(error.code.rawValue) attempt=\(attempt)")
            }
            try await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
        }
        throw Failure("连不上模型服务，请检查网络后重试")
    }

    // MARK: Act

    private enum Ending {
        /// With what the model should know about it.
        case next(String)
        case takenOver
        case finished(TaskEvent)
    }

    private func act(_ actions: [PhoneAction], _ view: View, step: Int, maxSteps: Int, _ callbacks: Callbacks) async throws -> Ending {
        var view = view
        for (index, action) in actions.enumerated() {
            try Task.checkCancellation()
            try checkPicture()
            if index > 0 {
                // What is typed now goes to a screen that the plan has not seen. It may ask for a password.
                try await Task.sleep(for: .milliseconds(350))
                let humanInputs = view.humanInputs
                guard phone.humanInputs == humanInputs else { return .takenOver }
                view = try await look()
                guard view.humanInputs == humanInputs else { return .takenOver }
            }

            if let risk = PhoneRisk.of(action, on: view.text) {
                if risk.isForPerson { return try await handOver(risk.question, step: step, maxSteps: maxSteps, callbacks) }
                let label = action.label(on: view.text)
                // The panel shows only the words. `AgentAction` has nothing that is done on a phone.
                let request = ConfirmationRequest(action: .wait(ms: 0, reason: risk.question), reason: risk.question,
                                                  targetLabel: action.summary(on: view.text))
                callbacks.emit(.requestConfirmation(request))
                guard await callbacks.confirm(request) else {
                    try Task.checkCancellation()
                    return .finished(.interrupted("已取消这一步，任务停止"))
                }
                callbacks.emit(.resolvedConfirmation)
                // The yes was for this screen. If it is another one by now, look and ask again.
                guard phone.humanInputs == view.humanInputs else { return .takenOver }
                let now = try await look()
                guard now.humanInputs == view.humanInputs else { return .takenOver }
                guard now.grid.change(since: view.grid) < 0.05, action.label(on: now.text) == label else {
                    return .next("用户同意了，但画面在这期间变了，所以没有执行。请按现在的画面重新决定。")
                }
            }

            switch action {
            case .done(let text): return .finished(.completed(text.isEmpty ? "任务已完成" : text))
            case .fail(let text): return .finished(.failed(text.isEmpty ? "没能完成任务" : text))
            case .handOver: return try await handOver(action.summary(on: view.text), step: step, maxSteps: maxSteps, callbacks)
            case .wait(let ms): try await Task.sleep(for: .milliseconds(ms))
            case .point: return .next("现在由你操作手机，不要用 point。")
            default:
                do {
                    if case .open(let name) = action {
                        try await open(name, view.humanInputs)
                    } else if let input = action.input(on: view.text) {
                        try await phone.perform(input, after: view.humanInputs)
                        if case .text = input {
                            _ = try await phone.confirmPasteAlertIfShown(after: view.humanInputs)
                        }
                    } else {
                        return .next("这个编号不在当前画面里，没有执行。")
                    }
                } catch PhoneAgentError.revoked {
                    return .takenOver
                } catch PhoneAgentError.refused {
                    return .next("手机没有接受这个操作。")
                } catch PhoneAgentError.failed {
                    try checkPicture()
                    throw Failure("iPhone 触控连接断开，任务已停止。重新连接后可以继续。")
                }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        return .next("已执行。")
    }

    /// Spotlight finds an app wherever it is on the home screens.
    private func open(_ name: String, _ humanInputs: Int) async throws {
        try await phone.perform(.button(.home), after: humanInputs)
        try await Task.sleep(for: .milliseconds(900))
        try await phone.perform(.swipe(fromX: 0.5, fromY: 0.35, toX: 0.5, toY: 0.62, ms: 250), after: humanInputs)
        try await Task.sleep(for: .milliseconds(900))
        try await phone.perform(.text(name), after: humanInputs)
        _ = try await phone.confirmPasteAlertIfShown(after: humanInputs)
        try await Task.sleep(for: .milliseconds(900))
        try await phone.perform(.key(usage: PhoneAction.Key.enter, times: 1), after: humanInputs)
        try await Task.sleep(for: .milliseconds(900))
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
            try? await Task.sleep(for: .milliseconds(300))
            guard phone.status.hasPicture, let frame = phone.frames.latest else { return }
            if frame.grid.change(since: grid) >= 0.08 { return }
        }
    }
}

extension PhoneAction {
    /// For the log, without anything that is on the phone.
    fileprivate var kind: String { String(describing: self).prefix { $0.isLetter }.lowercased() }
}
