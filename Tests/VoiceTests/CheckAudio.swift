import AVFoundation

// Default checks require no microphone. --check-device starts muted VoiceProcessingIO
// with no model host, recording, network traffic or audible output.
@main
struct CheckAudio {
    static func main() throws {
        setbuf(stdout, nil)
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        var description = mono.streamDescription.pointee
        description.mChannelsPerFrame = 9
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9)!
        guard let format = AVAudioFormat(streamDescription: &description, channelLayout: layout) else { throw AudioFailure.format }
        print(format)
        for primary in [false, true] {
            let converter = try Frames(source: format, voiceProcessed: true)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1536)!
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<9 {
                let amplitude: Float = ((channel == 0) == primary) ? 0.25 : 0
                buffer.floatChannelData![channel].update(repeating: amplitude, count: 1536)
            }
            var count = 0
            for _ in 0..<5 {
                try converter.push(buffer) { frame in
                    precondition(frame.count == 1024)
                    let peak = frame.withUnsafeBytes { bytes in
                        bytes.bindMemory(to: Int16.self).map { abs(Int($0)) }.max()!
                    }
                    precondition(primary ? peak > 7000 : peak < 5)
                    count += 1
                }
            }
            precondition(count >= 4)
        }
        print("Voice channel isolation passed")
        if CommandLine.arguments.contains("--check-device") {
            try checkDevice()
        }
    }

    static func checkDevice() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw AudioFailure.processing
        }
        let graph = AVAudioEngine()
        let audio = try DuplexAudio.call(.system, graph: graph)
        defer { audio.close() }
        graph.inputNode.isVoiceProcessingInputMuted = true
        precondition(graph.inputNode.isVoiceProcessingInputMuted)
        var packets = 0
        var failure: Error?
        audio.packet = { input, pcm, _ in
            precondition(input && pcm.count == 1024)
            packets += 1
        }
        audio.failed = { failure = $0 }
        try audio.startCall()
        let input = graph.inputNode.outputFormat(forBus: 0)
        let output = graph.outputNode.inputFormat(forBus: 0)
        precondition(input.sampleRate == output.sampleRate)
        precondition(graph.inputNode.isVoiceProcessingInputMuted)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 4))
        print("Running", graph.isRunning, "frames", packets, "muted",graph.inputNode.isVoiceProcessingInputMuted)
        precondition(graph.inputNode.isVoiceProcessingInputMuted)
        if let failure { throw failure }
        precondition(graph.isRunning && packets > 30)
        print("System AEC: input \(input.sampleRate), output \(output.sampleRate), \(packets) frames")
        try audio.setMuted(true)
        let before = packets
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        precondition(packets == before && graph.isRunning)
    }
}
