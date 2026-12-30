import Foundation
import OhMyDiveCore

#if os(iOS)
@preconcurrency import AVFoundation
@preconcurrency import Speech

/// iOS 原生语音输入管理器（AVAudioEngine + Apple SFSpeechRecognizer）：
/// - 自动请求麦克风与语音识别权限并给出清晰中文提示；
/// - 实时吐出流式文字到会话页，任务执行中喊出「停止 / 急停 / 别动」立刻中断；
/// - 停止录音时自动提交口述指令。
@MainActor
final class VoiceInputManager {
    private let store: DiveSessionStore
    private let audioEngine = AVAudioEngine()
    private let recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isRunning: Bool = false
    private var isStarting: Bool = false
    private var sessionToken: UInt64 = 0

    init(store: DiveSessionStore) {
        self.store = store
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
    }

    func startListening() {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        sessionToken &+= 1
        let startToken = sessionToken
        Task { @MainActor in
            defer {
                if self.sessionToken == startToken {
                    self.isStarting = false
                }
            }
            let micGranted = await requestMicrophonePermission()
            guard self.sessionToken == startToken, self.store.isVoiceListening else { return }
            guard micGranted else {
                store.reportVoiceError("未获得麦克风权限，请在系统设置中为 OhMyDive 开启麦克风。")
                return
            }
            let speechStatus = await requestSpeechPermission()
            guard self.sessionToken == startToken, self.store.isVoiceListening else { return }
            guard speechStatus == .authorized else {
                store.reportVoiceError("未获得语音识别权限，请在系统设置中开启语音识别。")
                return
            }
            beginAudioSessionAndRecognition(token: startToken)
        }
    }

    func stopListening() {
        sessionToken &+= 1
        isStarting = false
        guard isRunning else { return }
        isRunning = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func beginAudioSessionAndRecognition(token: UInt64) {
        guard let recognizer, recognizer.isAvailable else {
            store.reportVoiceError("当前系统语音识别暂不可用，请稍后重试或改用文字输入。")
            return
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            store.reportVoiceError("无法启动录音会话：\(error.localizedDescription)")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = false
        }
        self.recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        Self.installAudioTap(on: inputNode, format: format, request: request)
        do {
            audioEngine.prepare()
            try audioEngine.start()
            isRunning = true
            store.isVoiceListening = true
            store.statusBanner = "正在聆听，说完点击结束即可发送…"
        } catch {
            inputNode.removeTap(onBus: 0)
            store.reportVoiceError("麦克风启动失败：\(error.localizedDescription)")
            return
        }

        recognitionTask = Self.startRecognitionTask(
            recognizer: recognizer,
            request: request
        ) { [weak self] transcript, isFinal, errorMessage in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.sessionToken == token else { return }
                if let transcript {
                    if isFinal {
                        self.stopListening()
                        await self.store.commitVoiceTranscript(transcript)
                    } else {
                        await self.store.handleVoicePartialTranscript(transcript)
                    }
                }
                if let errorMessage, self.isRunning, self.sessionToken == token {
                    self.stopListening()
                    self.store.reportVoiceError("语音识别中断：\(errorMessage)")
                }
            }
        }
    }

    /// 必须在 `nonisolated` 上下文中创建音频采集闭包，避免 Swift 6 在 CoreAudio 实时 IO 线程上断言 `@MainActor` 导致 `SIGTRAP` 崩溃。
    private nonisolated static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    /// 必须在 `nonisolated` 上下文中创建语音识别回调，避免 Swift 6 在 Speech XPC 后台队列上断言 `@MainActor` 导致崩溃。
    private nonisolated static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (_ transcript: String?, _ isFinal: Bool, _ errorMessage: String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorMessage = error?.localizedDescription
            onEvent(transcript, isFinal, errorMessage)
        }
    }

    private nonisolated func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private nonisolated func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}
#endif
