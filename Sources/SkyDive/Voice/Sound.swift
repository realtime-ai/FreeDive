import AVFoundation
import Accelerate

enum AudioFailure: LocalizedError {
    case format, conversion, buffer, processing, deviceChange, start(Int, Int, Int)

    var errorDescription: String? {
        switch self {
        case .format: return "无法使用当前设备的音频格式，请检查输入和输出设备。"
        case .conversion: return "音频重采样失败，请重新开始通话。"
        case .buffer: return "无法创建音频缓冲区，请重新开始通话。"
        case .processing: return "语音处理未能启动，请检查麦克风和扬声器。"
        case .deviceChange: return "音频设备配置已改变，请重新开始通话。"
        case let .start(code, input, output):
            return "音频启动失败（Core Audio \(code)，输入 \(input) Hz，输出 \(output) Hz）。"
        }
    }
}

/// Keep filter state across callbacks, including partial 32 ms frames.
final class Frames {
    private let converter: AVAudioConverter
    private var pending = Data()
    // 32 bytes per millisecond at 16 kHz mono PCM16.
    var bufferedMS: Double { Double(pending.count) / 32 }

    init(source: AVAudioFormat, voiceProcessed: Bool = false) throws {
        guard source.sampleRate > 0, source.channelCount > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: mono) else { throw AudioFailure.format }
        // macOS Voice Processing I/O can expose extra channels (nine on M1 Pro).
        // Select just the processed microphone, never fold auxiliary channels into speech.
        if voiceProcessed { converter.channelMap = [0] }
        self.converter = converter
    }

    func push(_ buffer: AVAudioPCMBuffer, emit: (Data) -> Void) throws {
        let count = Double(buffer.frameLength) * 16000 / buffer.format.sampleRate
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                frameCapacity: AVAudioFrameCount(count + 128)),
              let samples = converted.int16ChannelData else { throw AudioFailure.buffer }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            if provided { state.pointee = .noDataNow; return nil }
            provided = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error else { throw AudioFailure.conversion }
        pending.append(Data(bytes: samples[0], count: Int(converted.frameLength) * 2))
        while pending.count >= 1024 {
            emit(Data(pending.prefix(1024)))
            pending.removeFirst(1024)
        }
    }
}

enum EchoMode {
    case system, external
    var name: String { self == .system ? "macOS 回声消除" : "自定义回声消除" }
}

private func amplitude(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
    var rms: Float = 0
    vDSP_rmsqv(samples, 1, &rms, vDSP_Length(buffer.frameLength))
    return min(1, sqrt(rms * 5))
}

/// Capture only. VoiceProcessingIO uses the system reference, with no playback nodes.
final class DuplexAudio {
    private let engine: AVAudioEngine
    private let mode: EchoMode
    private var closed = false
    private var micInstalled = false
    private var configurationObserver: NSObjectProtocol?
    private var recovery: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var hardwareMuted = false
    private var acceptAfter: UInt64 = 0
    private(set) var muted = false
    var level: ((_ input: Bool, _ value: Float) -> Void)?
    var packet: ((_ input: Bool, _ data: Data, _ endMS: Double) -> Void)?
    var failed: ((Error) -> Void)?

    private init(engine: AVAudioEngine, mode: EchoMode) {
        self.engine = engine
        self.mode = mode
    }

    static func call(_ mode: EchoMode, graph: AVAudioEngine = AVAudioEngine()) throws -> DuplexAudio {
        let input = graph.inputNode
        if mode == .system {
            // Configure before connecting the mixer or reading the tap formats.
            do { try input.setVoiceProcessingEnabled(true) }
            catch { throw AudioFailure.processing }
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingInputMuted = false
            guard input.isVoiceProcessingEnabled, graph.outputNode.isVoiceProcessingEnabled,
                  !input.isVoiceProcessingBypassed else { throw AudioFailure.processing }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        let output = graph.outputNode
        let outputFormat = output.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              outputFormat.channelCount > 0 else { throw AudioFailure.format }
        let audio = DuplexAudio(engine: graph, mode: mode)
        if mode == .system {
            // VoiceProcessingIO may initially report 48 kHz in and 44.1 kHz out.
            // Pin the mixer output to the processed input clock before installing taps.
            guard let format = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate,
                                             channels: outputFormat.channelCount) else { throw AudioFailure.format }
            graph.connect(graph.mainMixerNode, to: output, format: format)
        }
        return audio
    }

    func startCall() throws {
        do {
            if mode == .system { hardwareMuted = engine.inputNode.isVoiceProcessingInputMuted }
            try tap(engine.inputNode, input: true, frames: true)
            micInstalled = true
            do { try engine.start() }
            catch {
                throw AudioFailure.start((error as NSError).code,
                                         Int(engine.inputNode.outputFormat(forBus: 0).sampleRate),
                                         Int(engine.outputNode.inputFormat(forBus: 0).sampleRate))
            }
            guard processingOK else { throw AudioFailure.processing }
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                guard let self, !self.closed else { return }
                if !self.engine.isRunning || !self.processingOK { self.scheduleRecovery() }
            }
        } catch { close(); throw error }
    }

    // Bluetooth headsets negotiate a new I/O format as the mic opens. Wait for
    // the route to settle, then rebuild the converter, preserving hardware mute.
    private func scheduleRecovery() {
        guard !closed, recovery == nil else { return }
        guard recoveryAttempts < 3 else { failed?(AudioFailure.deviceChange); return }
        recoveryAttempts += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            self.recovery = nil
            do {
                if let observer = self.configurationObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.configurationObserver = nil
                }
                if self.micInstalled {
                    self.engine.inputNode.removeTap(onBus: 0)
                    self.micInstalled = false
                }
                self.engine.stop()
                guard self.processingOK else { throw AudioFailure.processing }
                self.acceptAfter = mach_absolute_time()
                if self.hardwareMuted || self.muted { self.engine.inputNode.isVoiceProcessingInputMuted = true }
                try self.startCall()
            } catch { self.failed?(error) }
        }
        recovery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private var processingOK: Bool {
        guard mode == .system else { return true }
        return engine.inputNode.isVoiceProcessingEnabled && engine.outputNode.isVoiceProcessingEnabled
            && !engine.inputNode.isVoiceProcessingBypassed
    }

    private func tap(_ node: AVAudioNode, input: Bool, frames: Bool) throws {
        let source = node.outputFormat(forBus: 0)
        guard source.channelCount > 0, source.sampleRate > 0 else { throw AudioFailure.format }
        let converter = frames ? try Frames(source: source, voiceProcessed: input && mode == .system) : nil
        node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(source.sampleRate * 0.032),
                        format: nil) { [weak self] buffer, time in
            let host = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
            var end = AVAudioTime.seconds(forHostTime: host) * 1000 - (converter?.bufferedMS ?? 0)
            let rms = amplitude(buffer)
            do {
                try converter?.push(buffer) { data in
                    end += 32
                    let stamp = end
                    DispatchQueue.main.async {
                        guard let self, !self.closed, !self.muted, host >= self.acceptAfter,
                              stamp - 32 >= AVAudioTime.seconds(forHostTime: self.acceptAfter) * 1000 else { return }
                        self.packet?(input, data, stamp)
                    }
                }
                DispatchQueue.main.async {
                    guard let self, !self.closed, !input || (!self.muted && host >= self.acceptAfter) else { return }
                    self.level?(input, rms)
                }
            } catch {
                DispatchQueue.main.async {
                    if let self, !self.closed { self.failed?(error) }
                }
            }
        }
    }

    func setMuted(_ value: Bool) throws {
        guard engine.isRunning, processingOK else { throw AudioFailure.processing }
        muted = value
        hardwareMuted = value
        acceptAfter = mach_absolute_time()
        if mode == .system { engine.inputNode.isVoiceProcessingInputMuted = value }
        if value { level?(true, 0) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        recovery?.cancel()
        recovery = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine.stop()
        if micInstalled { engine.inputNode.removeTap(onBus: 0) }
        if mode == .system { try? engine.inputNode.setVoiceProcessingEnabled(false) }
    }
}
