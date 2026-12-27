import Foundation

/// Working-memory thresholds (in estimated tokens) derived from a model's context window.
/// Even large-context models (e.g. 128K / 1M) are capped at `maxWorkingTokens` (32,768)
/// so stale screenshots and superseded AX trees are pruned in batches instead of snowballing
/// latency and cost.
public struct ContextLimits: Equatable, Sendable {
    public static let maxWorkingTokens = 32_768
    public static let imageTokens = 1_000
    public static let defaultKeepScreenshots = 2
    public static let maxStateChars = 12_000

    public let contextWindow: Int
    public let workingBudget: Int
    /// Unobserved history threshold that triggers background summarization after a run (50%).
    public let observe: Int
    /// Observations size that triggers secondary condensation (25%).
    public let reflect: Int
    /// Mid-run high-water mark: requests above this trigger batch pruning (50%).
    public let pruneHigh: Int
    /// Mid-run low-water target: batch pruning drains down to this level (30%).
    public let pruneLow: Int
    /// Maximum raw history left un-observed at the tail after an observation cut (15%).
    public let keepTail: Int

    public init(contextWindow: Int = maxWorkingTokens) {
        let safeWindow = max(contextWindow, 1)
        let budget = min(safeWindow, Self.maxWorkingTokens)
        self.contextWindow = safeWindow
        self.workingBudget = budget
        self.observe = Int((Double(budget) * 0.50).rounded())
        self.reflect = Int((Double(budget) * 0.25).rounded())
        self.pruneHigh = Int((Double(budget) * 0.50).rounded())
        self.pruneLow = Int((Double(budget) * 0.30).rounded())
        self.keepTail = Int((Double(budget) * 0.15).rounded())
    }

    public init(
        contextWindow: Int,
        workingBudget: Int,
        observe: Int,
        reflect: Int,
        pruneHigh: Int,
        pruneLow: Int,
        keepTail: Int
    ) {
        self.contextWindow = contextWindow
        self.workingBudget = workingBudget
        self.observe = observe
        self.reflect = reflect
        self.pruneHigh = pruneHigh
        self.pruneLow = pruneLow
        self.keepTail = keepTail
    }
}

/// Rough token estimator matching OpenSkydive's CJK-aware heuristic:
/// - CJK ideographs, kana, Hangul, and full-width forms: ~1 token per character.
/// - Other text (ASCII/Latin/digits/punctuation): ~3.5 characters per token.
/// - Images: fixed ~1,000 tokens per image.
/// Counting Chinese at 3.5 chars/token undercounts Chinese pages ~3x and lets requests blow
/// past 35K tokens without ever crossing `pruneHigh`.
public enum ContextTokenEstimator {
    @inline(__always)
    public static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x2E80...0x9FFF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF00...0xFFEF).contains(v)
            || (0x20000...0x3FFFF).contains(v)
    }

    public static func estimateText(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var total = 0
        var wide = 0
        for scalar in text.unicodeScalars {
            total += 1
            if isWideScalar(scalar) {
                wide += 1
            }
        }
        let nonWide = total - wide
        return Int(ceil(Double(nonWide) / 3.5 + Double(wide)))
    }

    public static func estimateMessage(_ message: ContextMessage) -> Int {
        var total = 4
        switch message.content {
        case .text(let s):
            total += estimateText(s)
        case .parts(let parts):
            for part in parts {
                switch part {
                case .text(let s):
                    total += estimateText(s)
                case .imageJPEG:
                    total += ContextLimits.imageTokens
                }
            }
        }
        for call in message.toolCalls {
            total += 4 + estimateText(call.name + call.arguments)
        }
        return total
    }
}

public enum ContextRole: String, Equatable, Sendable {
    case system
    case user
    case assistant
    case tool
}

/// Internal classification attached to each logged message so projection can prune
/// without parsing message text; never serialized into outgoing API payloads.
public enum ContextMessageKind: String, Equatable, Sendable {
    case instruction
    case state
    case screenshot
    case calls
    case result
    case assistant
}

public enum ContextContentPart: Equatable, Sendable {
    case text(String)
    case imageJPEG(Data, detail: String = "auto")
}

public enum ContextMessageContent: Equatable, Sendable {
    case text(String)
    case parts([ContextContentPart])
}

public struct ContextToolCall: Equatable, Sendable {
    public let id: String
    public let name: String
    public let arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct ContextMessage: Equatable, Sendable {
    public let role: ContextRole
    public var content: ContextMessageContent
    public let toolCallID: String?
    public let toolCalls: [ContextToolCall]

    // Non-serialized metadata (never included in JSON request body).
    public let kind: ContextMessageKind
    public let app: String?
    public let head: String?
    public let createdAt: Date

    public init(
        role: ContextRole,
        content: ContextMessageContent,
        toolCallID: String? = nil,
        toolCalls: [ContextToolCall] = [],
        kind: ContextMessageKind,
        app: String? = nil,
        head: String? = nil,
        createdAt: Date = Date()
    ) {
        self.role = role
        self.content = content
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
        self.kind = kind
        self.app = app
        self.head = head
        self.createdAt = createdAt
    }

    public var isCuttableUserInstruction: Bool {
        guard role == .user, kind != .screenshot else { return false }
        if case .text = content { return true }
        return false
    }
}

public struct ContextPruneReport: Equatable, Sendable {
    public let prunedCount: Int
    public let tokensBefore: Int
    public let tokensAfter: Int
    public let activeScreenshots: Int
    public let activeStates: Int

    public init(
        prunedCount: Int,
        tokensBefore: Int,
        tokensAfter: Int,
        activeScreenshots: Int,
        activeStates: Int
    ) {
        self.prunedCount = prunedCount
        self.tokensBefore = tokensBefore
        self.tokensAfter = tokensAfter
        self.activeScreenshots = activeScreenshots
        self.activeStates = activeStates
    }
}

/// Append-only conversation log + monotonic batch projection designed to preserve LLM
/// prefix KV-Cache across multi-step desktop runs:
/// 1. Raw `log` is append-only; whole messages are never deleted (preserving tool call pairs).
/// 2. `pruned` is a monotonically growing set of log indices replaced in-place with short
///    placeholders (`[screenshot dropped]` / `[app state superseded]`).
/// 3. Pruning uses hysteresis (`pruneHigh` 50% -> `pruneLow` 30% of a 32K working cap) so the
///    prompt prefix stays byte-identical across consecutive turns between batch drains.
/// 4. Two-pass scan always protects the latest 2 screenshots and the latest 1 UI state per app.
/// 5. HTTP 413 fallback (`shrinkOn413`) force-drops screenshots to 1 then 0 regardless of estimate.
public struct ContextThread: Sendable {
    public static let screenshotDroppedPlaceholder = "[screenshot dropped]"
    public static let stateSupersededPlaceholder = "[app state superseded]"

    public let limits: ContextLimits
    public let keepScreenshots: Int
    public private(set) var log: [ContextMessage] = []
    public private(set) var pruned: Set<Int> = []
    public private(set) var observedUntil: Int = 0
    public private(set) var observations: String = ""
    public private(set) var currentTask: String = ""
    /// Pinned long-task progress board injected into the system prompt; never pruned or compacted.
    public private(set) var pinnedProgressBoard: String = ""
    private var lastStateByApp: [String: String] = [:]

    public init(
        contextWindow: Int = ContextLimits.maxWorkingTokens,
        keepScreenshots: Int = ContextLimits.defaultKeepScreenshots
    ) {
        self.limits = ContextLimits(contextWindow: contextWindow)
        self.keepScreenshots = max(0, keepScreenshots)
    }

    public init(
        limits: ContextLimits,
        keepScreenshots: Int = ContextLimits.defaultKeepScreenshots
    ) {
        self.limits = limits
        self.keepScreenshots = max(0, keepScreenshots)
    }

    // MARK: - Append-Only Logging

    @discardableResult
    public mutating func appendInstruction(_ text: String, at date: Date = Date()) -> Int {
        log.append(ContextMessage(
            role: .user,
            content: .text(text),
            kind: .instruction,
            createdAt: date
        ))
        return log.count - 1
    }

    /// Appends an application UI state snapshot. If the raw state body is identical to the
    /// last full state recorded for `app`, logs a compact `.result` note instead so the earlier
    /// full state stays protected as that app's newest state.
    @discardableResult
    public mutating func appendState(
        app: String,
        head: String,
        stateBody: String,
        role: ContextRole = .user,
        toolCallID: String? = nil,
        at date: Date = Date()
    ) -> Int {
        let normalizedApp = app.isEmpty ? "Desktop" : app
        if !stateBody.isEmpty, lastStateByApp[normalizedApp] == stateBody {
            let text = "\(head)\nApp state unchanged: the last state of \(normalizedApp) above is still exact."
            log.append(ContextMessage(
                role: role,
                content: .text(text),
                toolCallID: toolCallID,
                kind: .result,
                app: normalizedApp,
                head: head,
                createdAt: date
            ))
            return log.count - 1
        }
        if !stateBody.isEmpty {
            lastStateByApp[normalizedApp] = stateBody
        }
        let body: String
        if stateBody.count > ContextLimits.maxStateChars {
            let prefix = stateBody.prefix(ContextLimits.maxStateChars)
            body = "\(prefix)\n... (truncated: \(stateBody.count - ContextLimits.maxStateChars) more chars not shown)"
        } else {
            body = stateBody
        }
        let content = body.isEmpty ? head : "\(head)\n\n\(body)"
        log.append(ContextMessage(
            role: role,
            content: .text(content),
            toolCallID: toolCallID,
            kind: body.isEmpty ? .result : .state,
            app: normalizedApp,
            head: head,
            createdAt: date
        ))
        return log.count - 1
    }

    @discardableResult
    public mutating func appendScreenshot(
        jpeg: Data,
        caption: String = "Screenshot of the current window.",
        detail: String = "auto",
        at date: Date = Date()
    ) -> Int {
        var parts: [ContextContentPart] = [.imageJPEG(jpeg, detail: detail)]
        if !caption.isEmpty {
            parts.append(.text(caption))
        }
        log.append(ContextMessage(
            role: .user,
            content: .parts(parts),
            kind: .screenshot,
            createdAt: date
        ))
        return log.count - 1
    }

    @discardableResult
    public mutating func appendAssistantText(_ text: String, at date: Date = Date()) -> Int {
        log.append(ContextMessage(
            role: .assistant,
            content: .text(text),
            kind: .assistant,
            createdAt: date
        ))
        return log.count - 1
    }

    @discardableResult
    public mutating func appendToolCalls(
        content: String = "",
        toolCalls: [ContextToolCall],
        at date: Date = Date()
    ) -> Int {
        log.append(ContextMessage(
            role: .assistant,
            content: .text(content),
            toolCalls: toolCalls,
            kind: .calls,
            createdAt: date
        ))
        return log.count - 1
    }

    @discardableResult
    public mutating func appendToolResult(
        toolCallID: String,
        text: String,
        at date: Date = Date()
    ) -> Int {
        log.append(ContextMessage(
            role: .tool,
            content: .text(text),
            toolCallID: toolCallID,
            kind: .result,
            createdAt: date
        ))
        return log.count - 1
    }

    // MARK: - Monotonic Projection & Two-Pass Batch Pruning

    /// Message `i` as seen by the planner. Pruned screenshots and superseded states become
    /// fixed short placeholders while keeping message structure and tool call pairing intact.
    public func view(at index: Int) -> ContextMessage {
        let msg = log[index]
        guard pruned.contains(index) else { return msg }
        switch msg.kind {
        case .screenshot:
            return ContextMessage(
                role: .user,
                content: .text(Self.screenshotDroppedPlaceholder),
                kind: .screenshot,
                createdAt: msg.createdAt
            )
        case .state:
            let header = msg.head ?? ""
            let replaced = header.isEmpty
                ? Self.stateSupersededPlaceholder
                : "\(header)\n\n\(Self.stateSupersededPlaceholder)"
            return ContextMessage(
                role: msg.role,
                content: .text(replaced),
                toolCallID: msg.toolCallID,
                kind: .state,
                app: msg.app,
                head: msg.head,
                createdAt: msg.createdAt
            )
        default:
            return msg
        }
    }

    /// Updates the pinned progress board rendered in `effectiveSystemPrompt(_:)`.
    /// Never cleared by `prune()` or `compact()`, keeping long-horizon goal/milestones intact.
    public mutating func setPinnedProgressBoard(_ boardText: String) {
        pinnedProgressBoard = boardText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func memoryBlock() -> String {
        var block = ""
        if !observations.isEmpty {
            block += "\n\nEarlier conversation observations (oldest first; raw messages omitted):\n<observations>\n\(observations)\n</observations>"
        }
        if !currentTask.isEmpty {
            block += "\n\n<current-task>\n\(currentTask)\n</current-task>"
        }
        if !pinnedProgressBoard.isEmpty {
            block += "\n\n【置顶阶段进度板（永不被上下文裁剪淘汰，请始终对照总目标与已完成进度推进，勿重复已完成阶段）】：\n<progress-board>\n\(pinnedProgressBoard)\n</progress-board>"
        }
        return block
    }

    public func effectiveSystemPrompt(_ systemPrompt: String) -> String {
        let mem = memoryBlock()
        return mem.isEmpty ? systemPrompt : systemPrompt + mem
    }

    public func projectedTokens(systemPrompt: String = "") -> Int {
        var total = systemPrompt.isEmpty ? 0 : ContextTokenEstimator.estimateText(effectiveSystemPrompt(systemPrompt)) + 4
        for i in observedUntil..<log.count {
            total += ContextTokenEstimator.estimateMessage(view(at: i))
        }
        return total
    }

    public var activeScreenshotCount: Int {
        var count = 0
        for i in observedUntil..<log.count where log[i].kind == .screenshot && !pruned.contains(i) {
            count += 1
        }
        return count
    }

    public var activeStateCount: Int {
        var count = 0
        for i in observedUntil..<log.count where log[i].kind == .state && !pruned.contains(i) {
            count += 1
        }
        return count
    }

    /// Hysteresis batch pruning:
    /// - If projected tokens <= `limits.pruneHigh` (50%), does nothing (prefix stays frozen).
    /// - Otherwise runs two passes:
    ///   1. Back-to-front whitelist protecting the latest `keepScreenshots` screenshots and
    ///      the latest 1 UI state per app.
    ///   2. Front-to-back adding oldest non-whitelisted screenshots/states to `pruned` until
    ///      projected tokens <= `limits.pruneLow` (30%).
    @discardableResult
    public mutating func prune(systemPrompt: String) -> ContextPruneReport {
        let before = projectedTokens(systemPrompt: systemPrompt)
        guard before > limits.pruneHigh else {
            return ContextPruneReport(
                prunedCount: 0,
                tokensBefore: before,
                tokensAfter: before,
                activeScreenshots: activeScreenshotCount,
                activeStates: activeStateCount
            )
        }

        // Pass 1 (back-to-front): build protected whitelist.
        var keep = Set<Int>()
        var seenApps = Set<String>()
        var shotsKept = 0
        if observedUntil < log.count {
            for i in stride(from: log.count - 1, through: observedUntil, by: -1) {
                let msg = log[i]
                if msg.kind == .screenshot && shotsKept < keepScreenshots {
                    keep.insert(i)
                    shotsKept += 1
                }
                if msg.kind == .state, let app = msg.app, !seenApps.contains(app) {
                    keep.insert(i)
                    seenApps.insert(app)
                }
            }
        }

        // Pass 2 (front-to-back): prune oldest non-protected screenshots & states down to pruneLow.
        var total = before
        var newlyPruned = 0
        for i in observedUntil..<log.count {
            guard total > limits.pruneLow else { break }
            let msg = log[i]
            guard !pruned.contains(i), !keep.contains(i),
                  msg.kind == .screenshot || msg.kind == .state else {
                continue
            }
            let costBefore = ContextTokenEstimator.estimateMessage(msg)
            pruned.insert(i)
            let costAfter = ContextTokenEstimator.estimateMessage(view(at: i))
            total -= max(0, costBefore - costAfter)
            newlyPruned += 1
        }

        return ContextPruneReport(
            prunedCount: newlyPruned,
            tokensBefore: before,
            tokensAfter: total,
            activeScreenshots: activeScreenshotCount,
            activeStates: activeStateCount
        )
    }

    // MARK: - HTTP 413 Emergency Fallback

    /// Prunes every screenshot except the newest `keep`, regardless of token estimate.
    @discardableResult
    public mutating func dropScreenshots(keeping keep: Int) -> Int {
        var remaining = max(0, keep)
        var dropped = 0
        guard observedUntil < log.count else { return 0 }
        for i in stride(from: log.count - 1, through: observedUntil, by: -1) {
            guard log[i].kind == .screenshot, !pruned.contains(i) else { continue }
            if remaining > 0 {
                remaining -= 1
                continue
            }
            pruned.insert(i)
            dropped += 1
        }
        return dropped
    }

    /// Emergency fallback for HTTP 413 Payload Too Large: drops down to 1 screenshot, then 0.
    /// Returns the number of screenshots newly dropped, or `nil` when status != 413 or nothing remains.
    public mutating func shrinkOn413(status: Int) -> Int? {
        guard status == 413 else { return nil }
        for keep in [1, 0] {
            let dropped = dropScreenshots(keeping: keep)
            if dropped > 0 {
                return dropped
            }
        }
        return nil
    }

    // MARK: - Observation Cut-Point & In-Place Memory Compaction

    /// Safe cut index strictly before a plain user instruction, never between a tool call,
    /// its results, and their screenshot; leaves at most `keepTail` tokens of raw history after it.
    public func cutPoint(keepTail: Int? = nil) -> Int {
        let budget = keepTail ?? limits.keepTail
        var tail = 0
        var cut = log.count
        guard log.count > observedUntil + 1 else { return log.count }
        for i in stride(from: log.count - 1, to: observedUntil, by: -1) {
            tail += ContextTokenEstimator.estimateMessage(view(at: i))
            if tail > budget { break }
            if log[i].isCuttableUserInstruction {
                cut = i
            }
        }
        return cut
    }

    /// Optimistic-concurrency activation of an async background observation summary.
    /// Only applies if `(from, base)` still matches the thread's current state, then compacts memory.
    @discardableResult
    public mutating func applyObservation(
        from: Int,
        cut: Int,
        base: String,
        observations newObservations: String,
        currentTask newTask: String? = nil
    ) -> Bool {
        guard from == observedUntil,
              base == observations,
              cut >= observedUntil,
              cut <= log.count else {
            return false
        }
        observations = newObservations
        if let newTask, !newTask.isEmpty {
            currentTask = newTask
        }
        observedUntil = cut
        compact()
        return true
    }

    /// Frees image data and superseded state strings that can never be sent again (pruned or observed).
    /// Replaced placeholders match `view(at:)`, so outgoing projected requests remain byte-identical.
    public mutating func compact() {
        for i in log.indices {
            if i >= observedUntil && !pruned.contains(i) { continue }
            switch log[i].kind {
            case .screenshot:
                if case .parts = log[i].content {
                    log[i].content = .text(Self.screenshotDroppedPlaceholder)
                }
            case .state:
                if let head = log[i].head {
                    let replaced = head.isEmpty
                        ? Self.stateSupersededPlaceholder
                        : "\(head)\n\n\(Self.stateSupersededPlaceholder)"
                    log[i].content = .text(replaced)
                }
            default:
                break
            }
        }
    }

    // MARK: - OpenAI / DeepSeek Chat Completions Serialization

    /// Projects the thread into Chat Completions `messages` dictionaries.
    /// - Set `mergeAdjacentUserMessages: false` for tool-call loops (`assistant -> tool -> user`).
    /// - Set `mergeAdjacentUserMessages: true` for plain-text streaming loops so adjacent user
    ///   entries (e.g. state + screenshot) coalesce into one `user` turn with strict user/assistant alternation.
    public func projectedMessages(
        systemPrompt: String,
        mergeAdjacentUserMessages: Bool = false
    ) -> [[String: Any]] {
        var result: [[String: Any]] = [
            ["role": ContextRole.system.rawValue, "content": effectiveSystemPrompt(systemPrompt)]
        ]
        var pendingUserParts: [[String: Any]] = []

        func flushPendingUser() {
            guard !pendingUserParts.isEmpty else { return }
            if pendingUserParts.count == 1,
               pendingUserParts[0]["type"] as? String == "text",
               let text = pendingUserParts[0]["text"] as? String {
                result.append(["role": ContextRole.user.rawValue, "content": text])
            } else {
                result.append(["role": ContextRole.user.rawValue, "content": pendingUserParts])
            }
            pendingUserParts.removeAll(keepingCapacity: true)
        }

        for i in observedUntil..<log.count {
            let msg = view(at: i)
            if mergeAdjacentUserMessages && msg.role == .user {
                switch msg.content {
                case .text(let s):
                    pendingUserParts.append(["type": "text", "text": s])
                case .parts(let parts):
                    for part in parts {
                        pendingUserParts.append(Self.encodePart(part))
                    }
                }
                continue
            }

            flushPendingUser()
            result.append(Self.encodeMessage(msg))
        }
        flushPendingUser()
        return result
    }

    private static func encodePart(_ part: ContextContentPart) -> [String: Any] {
        switch part {
        case .text(let s):
            return ["type": "text", "text": s]
        case .imageJPEG(let data, let detail):
            return [
                "type": "image_url",
                "image_url": [
                    "url": "data:image/jpeg;base64," + data.base64EncodedString(),
                    "detail": detail
                ]
            ]
        }
    }

    private static func encodeMessage(_ msg: ContextMessage) -> [String: Any] {
        var dict: [String: Any] = ["role": msg.role.rawValue]
        switch msg.content {
        case .text(let s):
            dict["content"] = s
        case .parts(let parts):
            dict["content"] = parts.map(encodePart)
        }
        if let toolCallID = msg.toolCallID, !toolCallID.isEmpty {
            dict["tool_call_id"] = toolCallID
        }
        if !msg.toolCalls.isEmpty {
            dict["tool_calls"] = msg.toolCalls.map { call -> [String: Any] in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": call.arguments
                    ]
                ]
            }
        }
        return dict
    }
}
