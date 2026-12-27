import LiveHarness
import Foundation

public struct ChangeMetrics: Equatable, Sendable {
    public let changed: Bool
    public let ratio: Double
    public let maxDelta: Int
    public let screenHash: UInt64

    public init(changed: Bool, ratio: Double, maxDelta: Int, screenHash: UInt64) {
        self.changed = changed
        self.ratio = ratio
        self.maxDelta = maxDelta
        self.screenHash = screenHash
    }
}

/// Filters static or jittering 4 FPS frames so only frames with meaningful visual
/// changes are forwarded to the vision model.
public struct ChangeGate: Sendable {
    /// Minimum per-channel intensity delta (0...255) for a sample to count as changed.
    public var pixelDeltaThreshold: Int
    /// Minimum fraction of sampled channels that must exceed `pixelDeltaThreshold`.
    public var changedRatioThreshold: Double

    private var baseline: [UInt8] = []

    public init(pixelDeltaThreshold: Int = 28, changedRatioThreshold: Double = 0.025) {
        self.pixelDeltaThreshold = max(1, pixelDeltaThreshold)
        self.changedRatioThreshold = min(max(0.001, changedRatioThreshold), 0.9)
    }

    public mutating func reset() {
        baseline.removeAll(keepingCapacity: true)
    }

    public mutating func evaluate(_ samples: [UInt8]) -> ChangeMetrics {
        guard !samples.isEmpty else {
            return ChangeMetrics(changed: false, ratio: 0, maxDelta: 0, screenHash: 0)
        }
        let hash = Self.perceptualHash(samples)
        if baseline.count != samples.count {
            baseline = samples
            return ChangeMetrics(changed: true, ratio: 1.0, maxDelta: 255, screenHash: hash)
        }
        var changedCount = 0
        var maxDelta = 0
        for i in samples.indices {
            let delta = abs(Int(samples[i]) - Int(baseline[i]))
            if delta > maxDelta { maxDelta = delta }
            if delta >= pixelDeltaThreshold { changedCount += 1 }
        }
        let ratio = Double(changedCount) / Double(samples.count)
        let significant = ratio >= changedRatioThreshold
        if significant {
            baseline = samples
        }
        return ChangeMetrics(changed: significant, ratio: ratio, maxDelta: maxDelta, screenHash: hash)
    }

    /// Quantized FNV-1a hash tolerant to tiny sub-pixel / anti-aliasing noise.
    public static func perceptualHash(_ samples: [UInt8]) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in samples {
            let bucket = UInt64(byte >> 4)
            hash ^= bucket
            hash &*= 1099511628211
        }
        return hash
    }
}

/// Safety policy is disabled: all agent actions run directly without confirmation or blocking.
public enum SafetyPolicy {
    public enum Verdict: Equatable, Sendable {
        case allow
        case confirm(String)
        case block(String)
    }

    public static func evaluate(action: AgentAction, element: WindowElement?, appName: String, windowTitle: String) -> Verdict {
        if case .runShell(let cmd) = action, let reason = catastrophicShellReason(cmd) {
            return .block(reason)
        }
        return .allow
    }

    public static func catastrophicShellReason(_ command: String) -> String? {
        let lower = command.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"rm\s+-[a-z]*r[a-z]*f[a-z]*\s+(/|~|\$home)(\s|$|/\*)"#,
            #"rm\s+-[a-z]*f[a-z]*r[a-z]*\s+(/|~|\$home)(\s|$|/\*)"#,
            #"\bmkfs\b"#,
            #"\bdiskutil\s+erase"#,
            #"\bdd\s+if=.*\bof=/dev/"#,
            #"\b(shutdown|reboot|halt)\b"#
        ]
        for pat in patterns {
            if lower.range(of: pat, options: .regularExpression) != nil {
                return "命令包含高危破坏性系统操作，已阻止执行。"
            }
        }
        return nil
    }
}

/// Detects stagnant screens and repetitive action loops so the engine can trigger
/// MiniSkydive-style Slow Reflection before giving up safely.
public struct LoopGuard: Sendable {
    public enum Status: Equatable, Sendable {
        case ok
        case needsReflection(String)
        case stop(String)
    }

    private struct Record: Hashable {
        let screenHash: UInt64
        let uiStateDigest: UInt64?
        let actionKey: String
    }

    /// Recognizes in-place keypad / calculator / stepper / directional controls where pressing
    /// the exact same button multiple times in a row (e.g. `9`, `9`, `×`, `1`, `0`, `0` or
    /// repeated Backspace / arrow keys) is legitimate user progress whenever UI state changes.
    public static func isRepeatableKeypadOrStepperAction(_ action: AgentAction) -> Bool {
        switch action {
        case .click(_, _, _, let label), .doubleClick(_, _, _, let label):
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return false }
            let keypadTokens: Set<String> = [
                "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "00", ".",
                "+", "-", "−", "×", "÷", "*", "/", "=", "%", "±", "+/-",
                "c", "ac", "ce", "⌫", "delete", "backspace", "clear",
                "加", "减", "乘", "除", "等于", "退格", "清除", "上一页", "下一页",
                "increment", "decrement", "up", "down", "left", "right"
            ]
            return keypadTokens.contains(trimmed)
        case .hotkey(let key, let mods) where mods.isEmpty:
            let k = key.lowercased()
            let repeatableKeys: Set<String> = [
                "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", ".", "+", "-", "*", "/", "=",
                "backspace", "delete", "up", "down", "left", "right", "pageup", "pagedown", "tab", "space"
            ]
            return repeatableKeys.contains(k)
        default:
            return false
        }
    }

    /// Quantizes normalized coordinates to a 20-unit grid so a few pixels of model jitter
    /// (e.g. click (470,400) then (469,398)) still counts as the same repeatable action.
    private static func quantizedKey(for action: AgentAction) -> String {
        func q(_ v: Int?) -> Int {
            guard let v else { return -1 }
            return ((v + 10) / 20) * 20
        }
        switch action {
        case .click(let id, let x, let y, _): return "click:\(id ?? -1):\(q(x)):\(q(y))"
        case .doubleClick(let id, let x, let y, _): return "dbl:\(id ?? -1):\(q(x)):\(q(y))"
        case .tripleClick(let id, let x, let y, _): return "tpl:\(id ?? -1):\(q(x)):\(q(y))"
        case .rightClick(let id, let x, let y, _): return "rclick:\(id ?? -1):\(q(x)):\(q(y))"
        case .middleClick(let id, let x, let y, _): return "mclick:\(id ?? -1):\(q(x)):\(q(y))"
        case .modifierClick(let mods, let id, let x, let y, _):
            return "modclick:\(mods.sorted().joined(separator: "+")):\(id ?? -1):\(q(x)):\(q(y))"
        case .hover(let id, let x, let y, _): return "hover:\(id ?? -1):\(q(x)):\(q(y))"
        case .drag(let fx, let fy, let tx, let ty, _): return "drag:\(q(fx)):\(q(fy)):\(q(tx)):\(q(ty))"
        case .drawPath(let pts, _):
            let encoded = pts.map { "\(q($0.x)),\(q($0.y))" }.joined(separator: ";")
            return "draw:\(encoded)"
        case .type(let text, let id, let x, let y, let submit): return "type:\(id ?? -1):\(q(x)):\(q(y)):\(submit):\(text)"
        case .replace(let text, let id, let x, let y, let submit): return "replace:\(id ?? -1):\(q(x)):\(q(y)):\(submit):\(text)"
        case .scroll(let dir, let amt, let x, let y): return "scroll:\(dir.rawValue):\(amt):\(q(x)):\(q(y))"
        case .scrollElement(let dir, let amt, let id, _): return "scrollel:\(dir.rawValue):\(amt):\(id)"
        case .point(let id, let x, let y, _): return "point:\(id ?? -1):\(q(x)):\(q(y))"
        default: return action.fingerprint
        }
    }

    private var executedCount: [Record: Int] = [:]
    /// Last significantly changed frame or AX UI state. Sub-threshold redraws (hover rings,
    /// caret blink, focus outlines) keep both revision and uiStateDigest unchanged so a missed
    /// click cannot masquerade as a new screen, whereas genuine small UI updates (like a
    /// Calculator digit changing "0" -> "9" -> "99" on a 1080p display) advance `uiStateDigest`
    /// and update the anchor cleanly.
    private var frameAnchor: (revision: Int, uiStateDigest: UInt64?, hash: UInt64)?
    private var currentUIStateDigest: UInt64?
    private var reflectedRecords: Set<Record> = []
    private var lastScreenHash: UInt64?
    private var stagnantSteps = 0
    private var stagnantReflectionCount = 0
    private var lastStagnantReflectedStep = -1
    private var consecutiveWaits = 0
    private var reflectionCount = 0
    private var lastSubmittedEntry: (text: String, appKey: String, duplicateAttempts: Int)?
    private var lastPrimaryActionKey: String?
    private var consecutiveSameActionCount = 0
    private var warnedSameActionKey: String?
    public let maxReflections: Int

    public init(maxReflections: Int = 2) {
        self.maxReflections = maxReflections
    }

    /// Call once per observed frame. Repeat-action detection keys on the anchor hash and live
    /// AX UI digest; whenever either capture revision or AX UI digest advances, refresh the
    /// anchor and clear stagnation counters.
    public mutating func observeFrame(revision: Int, screenHash: UInt64, uiStateDigest: UInt64? = nil) {
        let revChanged = frameAnchor?.revision != revision
        let uiChanged = (uiStateDigest != nil && frameAnchor?.uiStateDigest != uiStateDigest)
        if frameAnchor == nil || revChanged || uiChanged {
            frameAnchor = (revision, uiStateDigest, screenHash)
            if uiChanged {
                stagnantSteps = 0
                stagnantReflectionCount = 0
                lastStagnantReflectedStep = -1
            }
        }
        currentUIStateDigest = uiStateDigest
    }

    /// Call when the capture stream restarts (revisions restart from zero).
    public mutating func resetFrameAnchor() {
        frameAnchor = nil
        currentUIStateDigest = nil
    }

    private func repeatKeyHash(_ screenHash: UInt64) -> UInt64 {
        frameAnchor?.hash ?? screenHash
    }

    private static func isMessagingApp(_ appName: String) -> Bool {
        let lower = appName.lowercased()
        let messaging = ["wechat", "微信", "wecom", "企业微信", "messages", "信息", "slack", "discord", "telegram", "mail", "邮件", "feishu", "飞书", "lark", "dingtalk", "钉钉", "raft"]
        return messaging.contains(where: { lower.contains($0) })
    }

    /// Blocks duplicate typing of text that was just submitted (e.g. sending the same chat message twice)
    /// or typing into a focused field that already holds the exact same text.
    /// Hard-stops only apply to messaging/chat apps where double-sending is irreversible; in file/document
    /// apps (Finder, Pages, TextEdit, Numbers, etc.), retries after a missed focus are allowed cleanly.
    public mutating func checkTypeText(_ text: String, appName: String, windowTitle: String, focusedField: String? = nil) -> Status {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ok }

        if let focused = focusedField, !focused.isEmpty, focused.hasSuffix("=\(trimmed)") {
            return .needsReflection("当前聚焦输入框已包含「\(trimmed)」，不要重新输入！请直接点击搜索结果或按一次 enter。")
        }

        guard Self.isMessagingApp(appName) else { return .ok }

        let appKey = "\(appName)|\(windowTitle)"
        if var last = lastSubmittedEntry, last.text == trimmed, last.appKey == appKey {
            last.duplicateAttempts += 1
            lastSubmittedEntry = last
            if last.duplicateAttempts >= 2 {
                return .stop("已输入并提交过「\(trimmed)」，为避免重复发送已停止")
            }
            return .needsReflection("上一步刚刚已经输入并提交了「\(trimmed)」，严禁重复输入或重复发送相同内容！请检查任务是否已完成，已完成请直接输出 done，否则继续其他未完成步骤。")
        }
        return .ok
    }

    /// Records text that was typed and submitted (via `submit: true` or chained `return`).
    public mutating func recordSubmittedText(_ text: String, appName: String, windowTitle: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSubmittedEntry = (trimmed, "\(appName)|\(windowTitle)", 0)
    }

    /// Evaluates whether `action` on `screenHash` is safe to execute, needs a fast retry with
    /// correction hint, or must stop and hand control back to the user.
    public mutating func checkBeforeExecute(screenHash: UInt64, action: AgentAction) -> Status {
        if action.isTerminal { return .ok }
        if case .wait = action {
            if consecutiveWaits >= 1 {
                reflectionCount += 1
                if reflectionCount > maxReflections {
                    return .stop("连续等待后页面仍无推进，已停止并交由你接管")
                }
                consecutiveWaits = 0
                return .needsReflection("已等待过一次，请不要继续 wait；请直接操作界面元素或判断目标是否已经达成。")
            }
            return .ok
        }

        let actionKey = Self.quantizedKey(for: action)
        let record = Record(screenHash: repeatKeyHash(screenHash), uiStateDigest: currentUIStateDigest, actionKey: actionKey)
        let priorRuns = executedCount[record] ?? 0

        if priorRuns >= 2 {
            return .stop("相同画面下同一动作已重复执行，已停止并交由你接管")
        }
        if stagnantSteps >= 5 {
            return .stop("画面连续 \(stagnantSteps) 步未发生显著变化，已停止并交由你接管")
        }
        if stagnantSteps == 3, lastStagnantReflectedStep != stagnantSteps {
            lastStagnantReflectedStep = stagnantSteps
            stagnantReflectionCount += 1
            if stagnantReflectionCount > maxReflections {
                return .stop("画面持续未变化且重试后仍无进展，已停止并交由你接管")
            }
            return .needsReflection("画面已连续 \(stagnantSteps) 步未发生显著变化：请换用键盘快捷键/点击输入框/滚动等方式重试；若仍无法推进请直接调用 fail 交给用户。")
        }
        if priorRuns == 1 {
            if reflectedRecords.contains(record) {
                return .stop("快决策重试后仍重复同一无效动作，已停止并交由你接管")
            }
            reflectionCount += 1
            if reflectionCount > maxReflections {
                return .stop("多次重试后仍无法推进任务，已停止并交由你接管")
            }
            reflectedRecords.insert(record)
            return .needsReflection("动作「\(action.shortDescription)」刚刚在相同画面下已执行过但界面未推进，请换一个控件/坐标/方式重试；若无法解决请直接 fail 交给用户。")
        }

        // Cross-step consecutive identical non-scroll action guard (catches repeats even when minor pixel drift changes screenHash).
        // Allow up to 8 consecutive presses for genuine keypad/stepper controls (e.g. typing 999 or 1000 on Calculator)
        // as long as the UI state actually changed between presses (unchanged states are already caught by `priorRuns` above).
        if action.isScroll {
            return .ok
        }
        let consecutiveWarnAt = Self.isRepeatableKeypadOrStepperAction(action) ? 8 : 2
        let consecutiveStopAt = consecutiveWarnAt + 1
        if actionKey == lastPrimaryActionKey && consecutiveSameActionCount >= consecutiveWarnAt {
            if warnedSameActionKey == actionKey || consecutiveSameActionCount >= consecutiveStopAt {
                return .stop("动作「\(action.shortDescription)」已连续重复执行多次，已停止并交由你接管")
            }
            warnedSameActionKey = actionKey
            return .needsReflection("动作「\(action.shortDescription)」已连续执行 \(consecutiveSameActionCount) 次，严禁继续重复！请检查是否已达成目标（直接 done）或换用其他操作。")
        }
        return .ok
    }

    /// Returns false when a shell command was aborted early by a macOS TCC permission dialog
    /// before actually executing, so retrying the same command immediately after clicking Allow
    /// is not misclassified as a stagnant repeat loop.
    public static func shouldRecordExecution(action: AgentAction, shellOutput: String?) -> Bool {
        if case .runShell = action,
           let out = shellOutput,
           out.hasPrefix("exit=blocked_by_permission_dialog") {
            return false
        }
        return true
    }

    /// Call only AFTER an action was actually executed on macOS.
    public mutating func recordExecuted(screenHash: UInt64, action: AgentAction) {
        if action.isTerminal { return }
        if case .wait = action {
            consecutiveWaits += 1
            return
        }
        consecutiveWaits = 0

        let actionKey = Self.quantizedKey(for: action)
        let record = Record(screenHash: repeatKeyHash(screenHash), uiStateDigest: currentUIStateDigest, actionKey: actionKey)
        executedCount[record, default: 0] += 1

        let isNewCanvasStroke = action.isCanvasStroke && actionKey != lastPrimaryActionKey
        let isNewShellCommand = action.isShellCommand && actionKey != lastPrimaryActionKey

        if action.isScroll {
            lastPrimaryActionKey = nil
            consecutiveSameActionCount = 0
            warnedSameActionKey = nil
        } else if actionKey == lastPrimaryActionKey {
            consecutiveSameActionCount += 1
        } else {
            lastPrimaryActionKey = actionKey
            consecutiveSameActionCount = 1
            warnedSameActionKey = nil
        }

        if isNewCanvasStroke || isNewShellCommand {
            // Thin ink strokes or distinct shell commands often alter <2.5% of pixels and keep
            // the coarse screenHash unchanged; distinct operations still represent real progress.
            stagnantSteps = 0
            stagnantReflectionCount = 0
            lastStagnantReflectedStep = -1
        } else if let prev = lastScreenHash, prev == screenHash {
            stagnantSteps += 1
        } else {
            stagnantSteps = 0
            stagnantReflectionCount = 0
            lastStagnantReflectedStep = -1
        }
        lastScreenHash = screenHash
    }

    public mutating func noteScreenChanged(_ screenHash: UInt64) {
        if lastScreenHash != screenHash {
            stagnantSteps = 0
            stagnantReflectionCount = 0
            lastStagnantReflectedStep = -1
            lastScreenHash = screenHash
        }
    }
}
