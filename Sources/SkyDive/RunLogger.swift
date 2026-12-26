import Foundation

/// Lightweight structured run logger writing each task's execution trace to
/// `~/Library/Application Support/SkyDive/last-run.log` (and optionally stdout in CLI tests).
final class RunLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL?
    private let echoStdout: Bool
    private let formatter: DateFormatter

    static func defaultLogURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("SkyDive", isDirectory: true)
            .appendingPathComponent("last-run.log")
    }

    /// Appends a single line to the default run log without truncating existing content.
    static func appendLine(_ message: String) {
        let url = defaultLogURL()
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        let line = "[\(fmt.string(from: Date()))] \(message)\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? line.data(using: .utf8)?.write(to: url, options: .atomic)
        }
    }

    init(fileURL: URL? = RunLogger.defaultLogURL(), echoStdout: Bool = false) {
        self.fileURL = fileURL
        self.echoStdout = echoStdout
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        self.formatter = fmt
        if let fileURL {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    func log(_ message: String) {
        lock.lock()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        if echoStdout {
            fputs(line, stdout)
            fflush(stdout)
        }
        if let fileURL, let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
        lock.unlock()
    }
}
