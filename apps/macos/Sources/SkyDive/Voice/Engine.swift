import Foundation

typealias Message = [String: Any]

/// One private child per window. Only the pipe carries transcripts and PCM.
final class VoiceEngine {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "voice.pipe.write")
    private var active = true

    func start(receive: @escaping (Message) -> Void, ended: @escaping () -> Void) throws {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = env["SKYDIVE_VOICE_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent("Code/Qwen-Audio-Jev")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let runtime = Bundle.main.url(forResource: "VoiceRuntime", withExtension: nil)
            ?? source.appendingPathComponent("VoiceRuntime")
        let python = root.appendingPathComponent(".runtime/qwen3-tts/venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: runtime.appendingPathComponent("native_host.py").path)
        else { throw CocoaError(.fileNoSuchFile) }
        process.currentDirectoryURL = runtime
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        process.executableURL = python
        process.arguments = ["-B", "-u", "native_host.py"]
        var vars = env.filter {
            [
                "HOME", "PATH", "TMPDIR", "LANG",
                "VOICE_ASR", "VOICE_ASR_BACKEND",
                "VOICE_OMNI_ASR_BIN", "VOICE_OMNI_ASR_MODEL",
                "VOICE_HOTWORDS_FILE", "VOICE_HOTWORDS",
                "VOICE_JEV", "VOICE_JEV_PYTHON", "VOICE_JEV_BACKEND", "VOICE_JEV_THREADS",
            ].contains($0.key)
        }
        vars["VOICE_ROOT"] = root.path
        if vars["VOICE_OMNI_ASR_BIN"] == nil {
            let bundled = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/qwen3_asr_server")
            let devBuilt = source
                .appendingPathComponent(".build/omni-asr/Helpers/qwen3_asr_server")
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                vars["VOICE_OMNI_ASR_BIN"] = bundled.path
            } else if FileManager.default.isExecutableFile(atPath: devBuilt.path) {
                vars["VOICE_OMNI_ASR_BIN"] = devBuilt.path
            }
        }
        vars["HF_HUB_OFFLINE"] = "1"
        vars["DEEPSEEK_API_KEY"] = ModelCredentials.apiKey
        if Conversation.replayPath != nil {
            vars["DEEPSEEK_API_KEY"] = "offline"
            vars["SKYDIVE_CHECK"] = "1"
        }
        vars["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = vars
        try process.run()
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = Data()
            while true {
                let data = reader.availableData
                if data.isEmpty { break }
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[..<end]
                    if let message = try? JSONSerialization.jsonObject(with: line) as? Message {
                        DispatchQueue.main.async { receive(message) }
                    }
                    pending.removeSubrange(...end)
                }
            }
            DispatchQueue.main.async { ended() }
        }
    }

    func send(_ message: Message) {
        guard active else { return }
        let handle = input.fileHandleForWriting
        writer.async {
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
            data.append(10)
            try? handle.write(contentsOf: data)
        }
    }

    func close() {
        guard active else { return }
        active = false
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
    }
}
