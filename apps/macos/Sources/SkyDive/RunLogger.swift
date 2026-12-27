import Foundation
import DiveCore
import LiveHarness

/// Lightweight structured run logger writing each task's execution trace to
/// `~/Library/Application Support/SkyDive/last-run.log` (and optionally stdout in CLI tests).
final class RunLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL?
    private let echoStdout: Bool
    @MainActor private(set) var currentTrace: ExecutionTrace?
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

extension RunLogger {
    @MainActor
    func startTrace(mode: AgentMode) -> ExecutionTrace {
        let traceURL: URL? = fileURL == nil ? nil : ExecutionTrace.defaultLogURL()
        let trace = ExecutionTrace(fileURL: traceURL, mode: mode)
        if let url = trace.url { log("TRACE runID=\(trace.runID) file=\(url.path)") }
        currentTrace = trace
        return trace
    }

    static func classify(_ error: Error) -> ExecutionTrace.Reason {
        switch error {
        case is CancellationError: return .cancelled
        case is UserInterruption: return .interrupted
        case is TargetGeometry.Stale: return .staleTarget
        case is HumanYielded: return .humanYield
        case is SecureInputBlocked: return .secureInput
        case is CaptureStreamInterrupted: return .captureInterrupted
        case is URLError: return .network
        default:
            // Map local errors to stable codes. Error messages may contain confidential input.
            let message = error.localizedDescription
            if message.contains("DEEPSEEK_API_KEY") || message.contains("DeepSeek API Key") { return .missingKey }
            if message.contains("屏幕录制") { return .screenPermission }
            if message.contains("辅助功能") { return .accessibilityPermission }
            if message.contains("最大步骤") { return .stepLimit }
            if message.contains("重复") { return .loopStop }
            if message.contains("HTTP ") { return .network }
            return .executionFailed
        }
    }
}

extension InputController {
    @MainActor
    func traced(_ action: AgentAction, route: ExecutionTrace.Route, trace: ExecutionTrace,
                operation: () async throws -> Void) async rethrows {
        try await trace.perform(action, route: route, classify: RunLogger.classify) {
            try await operation()
            switch action {
            case .wait, .switchDisplay: return .init()
            default: break
            }
            var failure: ExecutionTrace.Reason?
            if action.isShellCommand, let output = lastShellOutput, !output.hasPrefix("exit=0") {
                failure = output.hasPrefix("exit=blocked_by_permission_dialog") ? .permissionDialog : .shellExit
            }
            return .init(method: lastActionMethod, hit: lastClickHit, shellFailed: failure)
        }
    }
}
