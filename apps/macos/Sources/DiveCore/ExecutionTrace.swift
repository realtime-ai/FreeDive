import Foundation
import LiveHarness

/// Unified, append-only JSONL execution log across runs.
/// Only the engine's main actor writes events; each line carries an ISO-8601 local timestamp (`ts`)
/// and short `runID` so AI tools can trace chronological execution without splitting per-task files.
/// Never pass raw prompts, window titles, tool output, or raw error descriptions to the writer.
@MainActor
public final class ExecutionTrace {
    public enum Route: String { case local, stream, structured, followUp, guide }
    public enum Outcome: String { case completed, failed, cancelled, interrupted, suspended }
    public enum Reason: String {
        case safety, notEditable, invalidElement, duplicateInput, loopRetry, loopStop
        case navigation, chainDisallowed, brake, staleTarget, secureInput, humanYield
        case captureInterrupted, speech, cancelled, interrupted, executionFailed
        case network, missingKey, screenPermission, accessibilityPermission, stepLimit
        case modelFailure, watchdog, shellExit, permissionDialog, unknown
    }

    public nonisolated static let defaultMaxFileBytes: UInt64 = 10 * 1024 * 1024

    public static func defaultLogURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("OhMyDive", isDirectory: true)
            .appendingPathComponent("ohmydive.jsonl")
    }

    private static let safeAppNames: Set<String> = [
        "Calculator", "计算器", "Finder", "访达", "Safari",
        "企业微信", "WeCom", "WeChat", "微信", "Feishu", "飞书", "Lark", "DingTalk", "钉钉",
        "System Settings", "系统设置", "Google Chrome", "Arc", "Firefox", "Microsoft Edge",
        "TextEdit", "文本编辑", "Notes", "备忘录", "Calendar", "日历", "Reminders", "提醒事项",
        "Mail", "邮件", "Terminal", "终端", "Preview", "预览", "Music", "音乐", "Messages", "信息",
        "Slack", "Discord", "Notion", "Cursor", "Visual Studio Code", "Xcode", "OhMyDive",
    ]

    private static let allowedMethods: Set<String> = [
        "click", "click-snap", "ax-press", "shell", "triple-click", "triple-click-snap",
        "middle-click", "middle-click-snap", "mod-click", "mod-click-snap", "hover", "hover-snap",
        "drag", "draw-path", "scroll", "scroll-at", "scroll-element", "replace", "key-seq",
    ]

    private static let safeRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuButton", "AXTextField", "AXTextArea", "AXSearchField",
        "AXComboBox", "AXLink", "AXStaticText", "AXCheckBox", "AXRadioButton", "AXTab",
        "AXRow", "AXCell", "AXGroup", "AXPopUpButton", "AXDisclosureTriangle",
    ]

    private static let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.timeZone = .current
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    public let runID = String(UUID().uuidString.prefix(8)).lowercased()
    public private(set) var url: URL?
    public private(set) var writeFailed = false
    private var handle: FileHandle?
    private var sequence = 0
    private var step = 0
    private var actionID = 0
    private var finished = false
    private let started = DispatchTime.now().uptimeNanoseconds
    private var stepStarted: Int?
    private var stepActions = 0
    private var stepReason: Reason?
    private var outcome: Outcome?
    private var previousHash: UInt64?
    private var lastAction: AgentAction?

    private var elapsed: Int { Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) }

    public init(fileURL: URL?, mode: AgentMode, maxFileBytes: UInt64 = ExecutionTrace.defaultMaxFileBytes) {
        guard let fileURL else { return }
        do {
            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), !isDir.boolValue {
                throw CocoaError(.fileWriteUnknown)
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: fileURL.path),
               let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? UInt64,
               size >= maxFileBytes {
                let backup = fileURL.appendingPathExtension("1")
                if fm.fileExists(atPath: backup.path) {
                    try? fm.removeItem(at: backup)
                }
                try? fm.moveItem(at: fileURL, to: backup)
            }
            let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            _ = fchmod(fd, 0o600)
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            url = fileURL
            write("run.start", ["mode": mode == .act ? "act" : "guide"])
        } catch { reportFailure() }
    }

    /// Extracts only the JSONL lines belonging to `runID` from the unified log file.
    public static func extractRunLines(from fileURL: URL, runID: String) -> String? {
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8), !raw.isEmpty else { return nil }
        let needle = "\"runID\":\"\(runID)\""
        let matched = raw.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { $0.contains(needle) }
        guard !matched.isEmpty else { return nil }
        return matched.joined(separator: "\n") + "\n"
    }

    /// Reads the most recent `limit` JSONL lines from the unified log file.
    public static func readRecentLines(from fileURL: URL, limit: Int = 200) -> String? {
        guard limit > 0,
              let raw = try? String(contentsOf: fileURL, encoding: .utf8), !raw.isEmpty else { return nil }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return nil }
        return lines.suffix(limit).joined(separator: "\n") + "\n"
    }

    private func reportFailure() {
        if !writeFailed { NSLog("OhMyDive: cannot write diagnostic JSONL for run %@", runID) }
        writeFailed = true
    }

    private func write(_ event: String, _ fields: [String: Any] = [:]) {
        guard !finished, let handle else { return }
        sequence += 1
        let now = Date()
        var row = fields
        row["v"] = 1
        row["ts"] = Self.isoFormatter.string(from: now)
        row["unixMs"] = Int64(now.timeIntervalSince1970 * 1000)
        row["runID"] = runID
        row["seq"] = sequence
        row["elapsedMs"] = elapsed
        row["step"] = step
        row["event"] = event
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(0x0a)
            try handle.write(contentsOf: data)
        } catch { reportFailure() }
    }

    public func beginStep(_ index: Int) {
        step = index
        stepActions = 0
        stepReason = nil
        stepStarted = elapsed
        write("step.start")
    }

    public func endStep() {
        guard let stepStarted else { return }
        var row: [String: Any] = ["durationMs": elapsed - stepStarted, "attempts": stepActions]
        row["reason"] = stepReason?.rawValue
        write("step.end", row)
        self.stepStarted = nil
    }

    public func frame(pid: Int32, app: String = "", revision: Int, hash: UInt64, ageMs: Int, timedOut: Bool, controls: Int, axMs: Int) {
        var row: [String: Any] = ["pid": pid, "revision": revision, "ageMs": ageMs,
                                  "timedOut": timedOut, "controls": controls, "axMs": axMs]
        // Only surface known app names. A user-created app name may be personal.
        if Self.safeAppNames.contains(app) { row["app"] = app }
        row["changed"] = previousHash.map { $0 != hash }
        previousHash = hash
        write("frame", row)
    }

    public func planning(attachImage: Bool, waitMs: Int) {
        write("plan.start", ["attachImage": attachImage, "waitMs": waitMs])
    }

    public func fallback(httpStatus: Int?) {
        var fields: [String: Any] = ["route": "structured"]
        fields["httpStatus"] = httpStatus
        write("plan.fallback", fields)
    }

    public func observe(_ event: TaskEvent) {
        switch event {
        case .completed: outcome = .completed
        case .failed: outcome = .failed
        case .interrupted: outcome = .interrupted
        case .suspended: outcome = .suspended
        case .requestConfirmation(let request): write("approval.request", details(request.action))
        case .completedStep(let record, let tokens):
            var fields: [String: Any] = ["tokens": tokens]
            fields["decisionMs"] = record.latencyMs
            fields["waitMs"] = record.waitMs
            fields["executeMs"] = record.executeMs
            write("step.metrics", fields)
        case .reflectionNote: write("reflection")
        default: break
        }
    }

    public func approval(_ allowed: Bool) { write("approval.result", ["allowed": allowed]) }

    public func skip(_ action: AgentAction, reason: Reason) {
        stepReason = reason
        var fields = details(action)
        fields["reason"] = reason.rawValue
        write("action.skipped", fields)
    }

    public func note(_ reason: Reason) {
        stepReason = reason
        write("step.notice", ["reason": reason.rawValue])
    }

    public func decision(_ action: AgentAction, route: Route) {
        var fields = details(action)
        fields["route"] = route.rawValue
        write("decision", fields)
    }

    public struct Receipt {
        public let method: String?
        public let hit: String?
        public let shellFailed: Reason?
        public init(method: String? = nil, hit: String? = nil, shellFailed: Reason? = nil) {
            self.method = method
            self.hit = hit
            self.shellFailed = shellFailed
        }
    }

    /// Writes before awaiting the OS, so a crash or hang leaves the attempted action identifiable.
    public func perform(_ action: AgentAction, route: Route, classify: (Error) -> Reason,
                        operation: () async throws -> Receipt) async rethrows {
        actionID += 1
        stepActions += 1
        let id = actionID
        let start = elapsed
        var attempt = details(action)
        attempt["actionID"] = id
        attempt["route"] = route.rawValue
        attempt["repeatPrevious"] = action == lastAction
        lastAction = action
        write("action.start", attempt)
        do {
            let receipt = try await operation()
            var result: [String: Any] = ["actionID": id, "durationMs": elapsed - start,
                                         "status": receipt.shellFailed == nil ? "returned" : "failed"]
            if let method = receipt.method {
                let normalized = method.hasPrefix("key-seq(") ? "key-seq" : method
                result["method"] = Self.allowedMethods.contains(normalized) ? normalized : "other"
            }
            if let hit = receipt.hit {
                let role = String(hit.prefix { $0 != " " })
                if Self.safeRoles.contains(role) { result["hitRole"] = role }
                if let label = action.clickLabel, !label.isEmpty, let quote = hit.firstIndex(of: "\""),
                   hit.hasSuffix("\"") {
                    let actual = hit[hit.index(after: quote)...].dropLast()
                    result["labelMatch"] = actual.trimmingCharacters(in: .whitespacesAndNewlines) == label
                }
            }
            if let reason = receipt.shellFailed { stepReason = reason; result["reason"] = reason.rawValue }
            write("action.end", result)
        } catch {
            let reason = classify(error)
            stepReason = reason
            write("action.end", ["actionID": id, "durationMs": elapsed - start,
                                 "status": "threw", "reason": reason.rawValue])
            throw error
        }
    }

    public func finish(_ result: Outcome? = nil, reason: Reason? = nil) {
        guard !finished else { return }
        endStep()
        let status = result ?? outcome ?? .failed
        var fields: [String: Any] = ["status": status.rawValue, "steps": step, "attempts": actionID]
        fields["reason"] = (reason ?? (status == .failed ? stepReason ?? .modelFailure : nil))?.rawValue
        write("run.end", fields)
        finished = true
        lastAction = nil
        try? handle?.close()
        handle = nil
    }

    private func details(_ action: AgentAction) -> [String: Any] {
        var row: [String: Any] = ["action": action.traceKind]
        row["elementID"] = action.requestedElementID
        switch action {
        case .click(_, let x, let y, _), .rightClick(_, let x, let y, _), .doubleClick(_, let x, let y, _),
             .middleClick(_, let x, let y, _), .tripleClick(_, let x, let y, _), .hover(_, let x, let y, _),
             .modifierClick(_, _, let x, let y, _), .point(_, let x, let y, _):
            row["x"] = x; row["y"] = y
        case .scroll(let direction, let amount, let x, let y):
            row["direction"] = direction.rawValue; row["amount"] = amount; row["x"] = x; row["y"] = y
        case .scrollElement(let direction, let amount, _, _):
            row["direction"] = direction.rawValue; row["amount"] = amount
        case .drag(let fx, let fy, let tx, let ty, _):
            row["fromX"] = fx; row["fromY"] = fy; row["toX"] = tx; row["toY"] = ty
        case .type(let text, _, _, _, let submit), .replace(let text, _, _, _, let submit):
            row["charCount"] = text.count; row["submit"] = submit
        case .keySequence(let strokes):
            row["keyCount"] = strokes.count
        case .wait(let ms, _):
            row["requestedMs"] = ms
        case .switchDisplay(let index):
            row["display"] = index
        default: break
        }
        return row
    }
}

private extension AgentAction {
    var clickLabel: String? {
        switch self {
        case .click(_, _, _, let label), .rightClick(_, _, _, let label), .doubleClick(_, _, _, let label),
             .tripleClick(_, _, _, let label), .middleClick(_, _, _, let label), .modifierClick(_, _, _, _, let label):
            return label
        default: return nil
        }
    }

    var traceKind: String {
        switch self {
        case .click: "click"
        case .doubleClick: "doubleClick"
        case .tripleClick: "tripleClick"
        case .rightClick: "rightClick"
        case .middleClick: "middleClick"
        case .modifierClick: "modifierClick"
        case .hover: "hover"
        case .drag: "drag"
        case .drawPath: "drawPath"
        case .type: "type"
        case .replace: "replace"
        case .hotkey: "hotkey"
        case .keySequence: "keySequence"
        case .scroll: "scroll"
        case .scrollElement: "scrollElement"
        case .openApp: "openApp"
        case .openURL: "openURL"
        case .runShell: "runShell"
        case .switchDisplay: "switchDisplay"
        case .point: "point"
        case .wait: "wait"
        case .done: "done"
        case .fail: "fail"
        }
    }
}
