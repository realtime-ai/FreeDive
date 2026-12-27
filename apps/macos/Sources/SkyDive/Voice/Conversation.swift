import AppKit
import AVFoundation
import Combine

struct Entry: Identifiable {
    let id = UUID()
    let user: Bool
    var text: String
}

final class Levels: ObservableObject {
    @Published var input: Float = 0
}

final class Conversation: ObservableObject {
    @Published var ready = false
    @Published var loading = "正在启动本地引擎"
    @Published var failure: String?
    @Published var notice: String?
    @Published var calling = false
    @Published var connecting = false
    @Published var requesting = false
    @Published private(set) var autoCall = false
    @Published var muted = false
    @Published var answering = false
    @Published var paused = false
    @Published var tasks: [LiveTask] = []
    private var newBubble = true
    var pendingCount: Int { tasks.filter { $0.active }.count }
    func cancelJob(_ id: String) { engine?.send(["kind":"cancel_task", "task_id":id]) }
    func togglePause() {
        engine?.send(["kind": paused ? "continue" : "pause"])
    }

    @Published var listening = false
    @Published var caption = ""
    @Published var held = ""
    @Published var speculativeStatus = ""
    @Published var history: [Entry] = []
    @Published var timing: [String: Double] = [:]
    @Published var reason = ""
    @Published var asrEngine = "omni_cpp"
    @Published var jevEngine = "onnx_int8"
    var asrEngineLabel: String {
        switch asrEngine {
        case "omni_cpp": return "SGLang Omni MLX C++ · 1.7B 8bit"
        case "python_mlx": return "Python MLX（回退模式）"
        default: return asrEngine
        }
    }
    var jevEngineLabel: String {
        switch jevEngine {
        case "onnx_int8": return "Qwen-Audio-3.1-Jev-Tiny · ONNX INT8"
        case "mlx_vlm": return "Qwen-Audio-3.1-Jev-Tiny · MLX"
        case "acoustic": return "尾部静音判停（回退模式）"
        default: return jevEngine
        }
    }
    func updateHotwords(_ words: [String]) {
        engine?.send(["kind": "set_hotwords", "hotwords": words, "persist": true])
    }
    private var voiceTarget = Conversation.replayPath != nil ? "console" : "panel"
    private var panelMode = "execute"
    private var desktopActive = false
    func setVoiceTarget(_ target: String, panelMode: String) {
        self.voiceTarget = target
        self.panelMode = panelMode
        sendVoiceTarget()
    }
    func setPanelMode(_ panelMode: String) {
        self.panelMode = panelMode
        sendVoiceTarget()
    }
    func setDesktopActive(_ active: Bool) {
        guard desktopActive != active else { return }
        desktopActive = active
        engine?.send(["kind": "desktop_state", "active": active])
    }
    private func sendVoiceTarget() {
        engine?.send([
            "kind": "set_voice_target",
            "target": voiceTarget,
            "panel_mode": panelMode,
        ])
    }
    var isVoiceActive: Bool { calling || connecting || requesting || autoCall }
    var isStarted: Bool { engine != nil }
    /// One-click voice entry from the main panel: starts the local engine if needed and
    /// begins a call as soon as it is ready. Clicking again while in a panel call finishes
    /// dictation (committing any buffered speech) and turns off the mic without killing any
    /// running desktop task.
    func quickCall() {
        if calling && voiceTarget == "panel" {
            finishPanelInput()
            return
        }
        if calling || connecting || requesting || autoCall {
            cancelOrEndCall()
            return
        }
        if failure != nil { autoCall = true; start(); return }
        if engine == nil { autoCall = true; start(); return }
        if ready { toggleCall() } else { autoCall = true }
    }
    func finishPanelInput() {
        autoCall = false
        endCall(cancelDesktop: false)
        engine?.send(["kind": "finish_input"])
    }
    func cancelOrEndCall() {
        autoCall = false
        if calling || connecting || requesting {
            toggleCall()
        }
    }
    var desktopEvent: ((Message) -> Void)?
    var onEnd: (() -> Void)?
    var onFloor: ((Bool) -> Void)?
    func desktopReply(_ message: Message) { engine?.send(message) }
    private var engine: VoiceEngine?
    let levels = Levels()
    @Published private(set) var echoMode: EchoMode = .system
    var echoLabel: String {
        if !calling { return echoMode.name + " · 通话时启用" }
        return echoMode.name + (muted ? " · 输入已静音" : " · 已开启")
    }
    static var replayPath: String? {
        let args = CommandLine.arguments
        return args.count == 3 && args[1] == "--voice-check" ? args[2] : nil
    }
    private let replay = Conversation.replayPath
    private let audioQueue = DispatchQueue(label: "ohmydive.voice.audio", qos: .userInitiated)
    private var callGeneration: UInt64 = 0
    private var microphone: DuplexAudio?
    private var turn = 0
    private var cancelled = false
    // VoiceSession numbers the frames it receives, starting at one.
    private var frameID = 0
    private var sentAt: [Int: TimeInterval] = [:]
    private var tailTime: TimeInterval?
    private var hangingUp = false

    var state: String {
        if failure != nil { return "连接中断" }
        if !ready { return "预热模型中" }
        if requesting { return "等待授权" }
        if connecting { return "开启麦克风" }
        if !held.isEmpty { return "等你继续" }
        if listening { return "正在听你说" }
        if paused { return "已暂停更新" }
        if answering { return "正在思考" }
        return calling ? (muted ? "已静音" : "正在聆听") : "准备就绪"
    }

    func start() {
        guard engine == nil else { return }
        signal(SIGPIPE, SIG_IGN)
        let host = VoiceEngine()
        engine = host
        hangingUp = false
        frameID = 0
        sentAt.removeAll()
        turn = 0
        cancelled = false
        loading = "正在加载语音识别"
        failure = nil
        notice = nil
        history.removeAll()
        tasks.removeAll()
        timing.removeAll()
        reason = ""
        do {
            try host.start(receive: { [weak self, weak host] message in
                guard let self, let host, self.engine === host else { return }
                self.receive(message)
            }, ended: { [weak self, weak host] in
                guard let self, let host, self.engine === host else { return }
                self.disconnected()
            })
        } catch { disconnected() }
    }

    private func bindAudio(_ input: DuplexAudio) {
        input.packet = { [weak self, weak input] _, data, endMS in
            guard let self, let input, self.microphone === input, self.calling, !self.muted else { return }
            self.sendFrame(data, endMS: endMS)
        }
        input.failed = { [weak self, weak input] error in
            guard let self, let input, self.microphone === input else { return }
            self.micFailed(error.localizedDescription)
        }
        input.level = { [weak self, weak input] _, value in
            guard let self, let input, self.microphone === input else { return }
            self.levels.input = value
        }
    }

    private func endCall(cancelDesktop: Bool = true) {
        callGeneration &+= 1
        if cancelDesktop { onEnd?() }
        let oldMic = microphone
        microphone = nil
        levels.input = 0
        calling = false
        connecting = false
        requesting = false
        muted = false
        if let oldMic {
            audioQueue.async { oldMic.close() }
        }
    }

    func dismissBanner() {
        failure = nil
        notice = nil
    }

    func shutdown() {
        callGeneration &+= 1
        autoCall = false
        onEnd?()
        calling = false
        connecting = false
        requesting = false
        ready = false
        muted = false
        clearTurn()
        let oldMic = microphone
        microphone = nil
        if let oldMic {
            audioQueue.async { oldMic.close() }
        }
        engine?.close()
        engine = nil
    }

    private func disconnected() {
        autoCall = false
        shutdown()
        ready = false
        calling = false
        connecting = false
        requesting = false
        muted = false
        clearTurn()
        if replay != nil { print("Replay disconnected"); NSApp.terminate(nil) }
        if failure == nil { failure = "无法连接本地引擎，请检查运行环境。" }
    }

    func toggleCall() {
        if calling || connecting || requesting {
            autoCall = false
            hangingUp = true
            interrupt(command: ["kind":"hangup"])
            endCall()
            return
        }
        guard ready else { return }
        requesting = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.ready, self.requesting else { return }
                self.requesting = false
                if granted {
                    self.openMic()
                } else {
                    self.notice = "请在「系统设置 → 隐私与安全性 → 麦克风」中允许 OhMyDive 访问。"
                }
            }
        }
    }

    private func openMic() {
        notice = nil
        if answering { interrupt() }
        callGeneration &+= 1
        let gen = callGeneration
        let oldMic = microphone
        microphone = nil
        let mode = echoMode
        connecting = true
        audioQueue.async { [weak self] in
            oldMic?.close()
            do {
                let input = try DuplexAudio.call(mode)
                guard let self else { input.close(); return }
                self.bindAudio(input)
                try input.startCall()
                DispatchQueue.main.async {
                    guard self.callGeneration == gen, self.engine != nil else {
                        self.audioQueue.async { input.close() }
                        return
                    }
                    self.microphone = input
                    self.connecting = false
                    self.calling = true
                    self.muted = false
                }
            } catch AudioFailure.processing {
                DispatchQueue.main.async {
                    guard let self, self.callGeneration == gen else { return }
                    self.micFailed("macOS 回声消除无法开启。请检查输入和输出设备，或改用文字对话。")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.callGeneration == gen else { return }
                    self.micFailed(error.localizedDescription)
                }
            }
        }
    }

    private func micFailed(_ reason: String) {
        hangingUp = true
        interrupt(command: ["kind":"hangup"])
        endCall()
        notice = reason
    }

    private func sendFrame(_ frame: Data, endMS: Double? = nil) {
        frameID += 1
        sentAt[frameID] = ProcessInfo.processInfo.systemUptime
        sentAt[frameID - 1024] = nil
        var message: Message = ["kind": "mic", "pcm": frame.base64EncodedString()]
        if let endMS { message["end_ms"] = endMS }
        engine?.send(message)
    }

    func toggleMute() {
        guard calling else { return }
        do {
            guard let microphone else { return }
            try microphone.setMuted(!muted)
            muted = microphone.muted
            if muted { engine?.send(["kind": "mute"]) }
        } catch { micFailed(error.localizedDescription) }
    }

    func submit() {
        engine?.send(["kind": "submit", "text": held, "turn": turn])
    }

    func sendText(_ text: String) {
        guard ready, !text.isEmpty else { return }
        engine?.send(["kind": "text", "text": text])
    }

    func interrupt(command: Message = ["kind": "stop"]) {
        cancelled = true
        clearTurn()
        engine?.send(command)
    }

    private func clearTurn() {
        paused = false
        newBubble = true
        answering = false
        listening = false
        held = ""
        caption = ""
        speculativeStatus = ""
    }

    private func receive(_ message: Message) {
        guard let kind = message["kind"] as? String else { return }
        let text = message["text"] as? String ?? ""
        let token = message["turn"] as? Int ?? 0
        if replay != nil && kind != "pcm" { print(kind, text) }
        if kind == "hangup_ack" {
            hangingUp = false
            turn = token
            cancelled = false
            tasks.removeAll()
            clearTurn()
            return
        }
        if hangingUp { return }
        if kind == "task", let task = LiveTask(message) {
            if replay != nil {
                print(task.title, task.state, task.delivery)
                if task.category == "desktop" && task.delivery == "delivered" {
                    let launched = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").isEmpty
                    if launched && task.result.contains("已完成") && history.last?.text == task.result {
                        print("PASS: calculator running, desktop result displayed")
                    }
                    NSApp.terminate(nil)
                }
            }
            tasks.removeAll { $0.id == task.id }
            tasks.insert(task, at: 0)
            if tasks.count > 24, let i = tasks.lastIndex(where: { !$0.active }) { tasks.remove(at:i) }
            return
        }
        if kind.hasPrefix("desktop_") {
            desktopEvent?(message)
            return
        }
        if token < turn || (cancelled && token == turn && kind != "error") { return }
        if ["speech", "duck", "hold"].contains(kind) { onFloor?(true) }
        if ["user", "resume", "paused", "error", "stop"].contains(kind) { onFloor?(false) }
        switch kind {
        case "loaded":
            loading = message["name"] as? String == "asr" ? "语音识别就绪，预热话轮判断" : "话轮判断就绪，预热语音识别"
        case "ready":
            turn = token
            if let engineName = message["asr_engine"] as? String, !engineName.isEmpty {
                asrEngine = engineName
            }
            if let jevName = message["jev_engine"] as? String, !jevName.isEmpty {
                jevEngine = jevName
            }
            ready = true
            sendVoiceTarget()
            if desktopActive {
                engine?.send(["kind": "desktop_state", "active": true])
            }
            if let replay { runReplay(replay) }
            if autoCall {
                autoCall = false
                toggleCall()
            }
        case "hotwords":
            if let engineName = message["asr_engine"] as? String, !engineName.isEmpty {
                asrEngine = engineName
            }
            if let words = message["hotwords"] as? [String] {
                Task { @MainActor in
                    HotwordStore.shared.syncFromRuntime(words)
                }
            }
        case "fatal": failure = text
        case "error": notice = text
        case "speech", "duck":
            held = ""
            listening = true
            notice = nil
        case "partial": caption = text
        case "speculative":
            let st = message["state"] as? String ?? ""
            let tier = message["tier"] as? String ?? ""
            switch st {
            case "started":
                speculativeStatus = tier == "desktop" ? "后台预推理中" : "后台预热中"
            case "blocked_high_risk":
                speculativeStatus = "高危禁抢跑"
            case "hit":
                speculativeStatus = "抢跑命中"
            case "cancelled":
                speculativeStatus = ""
            default:
                break
            }
        case "hold":
            held = text
            caption = text
            listening = false
        case "judge": reason = message["reason"] as? String ?? ""
        case "paused":
            paused = true
            listening = false
            held = ""
            caption = ""
            speculativeStatus = ""
        case "resume":
            paused = false
            listening = false
            held = ""
            caption = ""
            speculativeStatus = ""
        case "stop":
            turn = token
            cancelled = false
            clearTurn()
        case "announcement":
            answering = true
            timing = [:]
            tailTime = nil
            reason = "后台任务结果"
        case "user":
            history.append(Entry(user: true, text: text))
            answering = message["answering"] as? Bool == true
            speculativeStatus = ""
            timing = [:]
            merge(message["timing"])
            tailTime = timing["voice_frame"].flatMap { sentAt[Int($0)] }
            notice = nil
            if timing.isEmpty { reason = "文字输入" }
        case "line":
            if newBubble, let tailTime {
                timing["display_ms"] = (ProcessInfo.processInfo.systemUptime - tailTime) * 1000
            }
            if !newBubble && history.last?.user == false {
                history[history.count - 1].text += text
            } else { history.append(Entry(user: false, text: text)) }
            newBubble = false
        case "line_end":
            if let index = message["index"] as? Int {
                engine?.send(["kind": "heard", "turn": token, "index": index])
            }
        case "metrics": merge(message["metrics"])
        case "done":
            merge(message["metrics"])
            answering = false
            engine?.send(["kind": "played", "turn": token])
            if replay != nil { print("text complete", token, timing) }
        default: break
        }
    }

    private func merge(_ raw: Any?) {
        for (key, value) in raw as? Message ?? [:] {
            if let number = value as? NSNumber { timing[key] = number.doubleValue }
        }
    }

    // Opt-in smoke test, no microphone or audible output. Only use synthetic fixtures.
    private func runReplay(_ path: String) {
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let size = AVAudioFrameCount(file.processingFormat.sampleRate * 0.032)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: size) else { throw AudioFailure.buffer }
            let frames = try Frames(source: file.processingFormat)
            let silence = Data(count: 1024)
            var packets = Array(repeating: silence, count: 10)
            while file.framePosition < file.length {
                try file.read(into: buffer, frameCount: size)
                try frames.push(buffer) { packets.append($0) }
            }
            // Drain filter delay and the last partial frame with silence.
            guard let channels = buffer.floatChannelData else { throw AudioFailure.format }
            buffer.frameLength = size
            for channel in 0..<Int(file.processingFormat.channelCount) {
                channels[channel].update(repeating: 0, count: Int(size))
            }
            try frames.push(buffer) { packets.append($0) }
            packets += Array(repeating: silence, count: 100)
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                print("Replay timeout")
                NSApp.terminate(nil)
            }
            for (i, packet) in packets.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.032) {
                    self.sendFrame(packet)
                }
            }
        } catch { print("Replay error", error); NSApp.terminate(nil) }
    }
}
