import LiveHarness
import AppKit
import SwiftUI
import DiveCore

/// Owned by SkyDiveSession. Desktop IDs are independent from transient speech turns.
@MainActor
final class VoiceBridge: NSObject {
    let model = Conversation()
    private weak var session: SkyDiveSession?
    private var owner: String?
    private var queued: String?
    private var guideStep: Int?
    private var request: UUID?

    func bind(_ session: SkyDiveSession) {
        self.session = session
        model.desktopEvent = { [weak self] in self?.receive($0) }
        model.onEnd = { [weak self] in self?.cancel() }
        model.onFloor = { [weak self] speaking in
            guard let self, self.owner != nil else { return }
            self.session?.voiceFloor(speaking)
        }
    }

    /// Preload local ASR + Jev models in the background so opening voice input is instant.
    func preload() {
        let panelMode = (session?.mode == .guide) ? "guide" : "execute"
        model.setVoiceTarget("panel", panelMode: panelMode)
        model.start()
    }

    /// Reboots the voice engine after API credentials are saved in Settings.
    func restartAfterCredentialUpdate() {
        if model.failure != nil || !model.isStarted {
            model.shutdown()
            preload()
        }
    }

    func syncPanelMode(_ mode: AgentMode) {
        model.setPanelMode(mode == .guide ? "guide" : "execute")
    }

    func syncDesktopActive(_ active: Bool) {
        model.setDesktopActive(active)
    }

    /// Single voice entry inside the main panel composer: toggles voice input directly,
    /// streaming captions into CallStrip and immediately executing committed tasks.
    func quickCall() {
        let panelMode = (session?.mode == .guide) ? "guide" : "execute"
        model.setVoiceTarget("panel", panelMode: panelMode)
        model.quickCall()
    }

    private func cancel() {
        queued = nil
        session?.cancelVoicePrePlan(specID: nil, reason: "voice_ended")
        guard owner != nil else { return }
        owner = nil
        session?.voiceFloor(false)
        session?.stop(reason: "语音桌面任务已停止")
    }

    private func receive(_ message: Message) {
        guard let session else { return }
        switch message["kind"] as? String {
        case "desktop_preplan":
            guard Conversation.replayPath == nil,
                  let specID = message["spec_id"] as? String, !specID.isEmpty,
                  let goal = message["text"] as? String, !goal.isEmpty,
                  let mode = message["mode"] as? String, ["guide", "execute"].contains(mode) else { return }
            session.prepareVoicePrePlan(specID: specID, goal: goal, guide: mode == "guide")
            return
        case "desktop_preplan_cancel":
            let specID = message["spec_id"] as? String
            let reason = message["reason"] as? String ?? "cancelled"
            session.cancelVoicePrePlan(specID: specID, reason: reason)
            return
        default:
            break
        }
        guard let id = message["task_id"] as? String, !id.isEmpty else { return }
        switch message["kind"] as? String {
        case "desktop_stop":
            session.cancelVoicePrePlan(specID: nil, reason: "desktop_stop")
            if session.isWorking { session.stop(reason: "已根据语音指令停止") }
        case "desktop_cancel":
            session.cancelVoicePrePlan(specID: nil, reason: "desktop_cancel")
            if queued == id { queued = nil }
            if owner == id { cancel() }
        case "desktop_next":
            if owner == id && session.state.phase == .guiding { session.advanceGuideStep() }
        case "desktop_start":
            guard let goal = message["text"] as? String, !goal.isEmpty,
                  let mode = message["mode"] as? String, ["guide", "execute"].contains(mode),
                  owner != id && queued != id else { return }
            let specID = message["spec_id"] as? String
            if Conversation.replayPath != nil {
                guard mode == "execute", LocalCommand.parse(goal) == .openApp(name: "Calculator") else {
                    result(id, "测试仅支持打开计算器。")
                    return
                }
            }
            if session.state.isActive || owner != nil {
                // Mid-task voice modification: immediately cancel the running task and its in-flight LLM,
                // then hand off seamlessly to the new voice goal within the same multi-turn session.
                owner = nil
                queued = id
                session.submitVoice(goal, guide: mode == "guide", specID: specID)
                owner = id
                queued = nil
                guideStep = nil
                request = nil
                return
            }
            queued = id
            Task { [weak self] in
                await session.waitForPreviousRun()
                guard let self, self.queued == id else { return }
                self.queued = nil
                self.owner = id
                self.guideStep = nil
                self.request = nil
                session.submitVoice(goal, guide: mode == "guide", specID: specID)
                if !session.isWorking { self.finish("未启动桌面任务。") }
            }
        default: break
        }
    }

    func progress(_ state: TaskSessionState) {
        guard let id = owner else { return }
        var phase = "working"
        var text = "正在执行第\(max(state.step, 1))步。"
        if let pending = state.pendingConfirmation {
            guard pending.id != request else { return }
            request = pending.id
            phase = "confirm"
            text = "这一步需要你在悬浮面板手动确认。"
        } else if state.phase == .guiding {
            guard guideStep != state.step else { return }
            guideStep = state.step
            phase = "guide"
            text = state.message
        } else if state.phase != .acting && state.phase != .observing { return }
        model.desktopReply(["kind":"desktop_progress","task_id":id,"phase":phase,"text":text])
    }

    private func result(_ id: String, _ text: String) {
        model.desktopReply(["kind":"desktop_result","task_id":id,"text":String(text.prefix(300))])
    }

    func finish(_ text: String) {
        guard let id = owner else { return }
        owner = nil
        session?.voiceFloor(false)
        result(id, text)
    }
}

struct CallStrip: View {
    @ObservedObject var model: Conversation
    private var isStarting: Bool { !model.calling && model.isVoiceActive }
    private var subtitle: String {
        if !model.ready { return model.loading }
        if model.requesting { return "等待麦克风授权…" }
        if model.connecting { return "正在开启麦克风…" }
        if !model.caption.isEmpty { return model.caption }
        if model.answering { return model.history.last?.text ?? "" }
        return "直接说出指令即自动执行 · 说「停止操作」取消"
    }
    var body: some View {
        HStack(spacing: 10) {
            if isStarting {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(model.muted ? .orange : .green).frame(width: 7, height: 7)
            }
            Text(model.state).fontWeight(.medium)
            if !model.speculativeStatus.isEmpty {
                Text(model.speculativeStatus)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
            Text(subtitle)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 0)
            if !model.held.isEmpty {
                Button("发送") { model.submit() }
                Button("丢弃") { model.interrupt() }
            }
            if isStarting {
                Button { model.cancelOrEndCall() } label: {
                    Image(systemName: "xmark")
                }.help("取消开启语音")
            } else {
                Button { model.toggleMute() } label: {
                    Image(systemName: model.muted ? "mic.slash.fill" : "mic.fill")
                }.help(model.muted ? "取消静音" : "静音")
                Button { model.finishPanelInput() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }.help("结束语音输入")
            }
        }
        .buttonStyle(.plain).font(.system(size: 12))
        .padding(.horizontal, 12).frame(height:34)
        .background(.primary.opacity(0.06), in: Capsule())
    }
}
