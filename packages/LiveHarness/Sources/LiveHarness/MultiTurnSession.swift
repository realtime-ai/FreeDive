import Foundation

public enum ConversationTurnKind: String, Equatable, Sendable {
    case initial
    case followUp
    case steer

    public var badgeText: String {
        switch self {
        case .initial: return "首轮"
        case .followUp: return "追问"
        case .steer: return "中途修改"
        }
    }
}

public enum ConversationTurnStatus: String, Equatable, Sendable {
    case running
    case completed
    case superseded
    case interrupted
    case failed
}

public struct ConversationTurn: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let generation: UInt64
    public let goal: String
    public let mode: AgentMode
    public let kind: ConversationTurnKind
    public var status: ConversationTurnStatus
    public var outcome: String
    public var executedActions: [String]
    public let startedAt: Date
    public var finishedAt: Date?

    public init(
        id: UUID = UUID(),
        index: Int,
        generation: UInt64,
        goal: String,
        mode: AgentMode,
        kind: ConversationTurnKind,
        status: ConversationTurnStatus = .running,
        outcome: String = "",
        executedActions: [String] = [],
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.index = index
        self.generation = generation
        self.goal = goal
        self.mode = mode
        self.kind = kind
        self.status = status
        self.outcome = outcome
        self.executedActions = executedActions
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public struct TurnLaunchPlan: Equatable, Sendable {
    public let generation: UInt64
    public let turn: ConversationTurn
    public let interruptedPreviousGoal: String?
    public let priorContextForModel: String?
}

/// Pure, generation-versioned multi-turn conversation state machine.
/// Supports:
/// 1. Multi-turn follow-ups that preserve prior goals, actions, and outcomes.
/// 2. Mid-task modification ("steer"): immediately supersedes an active run, snapshots its
///    completed partial actions, bumps the monotonic generation so stale callbacks/defers
///    from the cancelled run are discarded, and produces a steering prompt for the LLM.
public struct MultiTurnSession: Equatable, Sendable {
    public static let maxStoredTurns = 12

    public private(set) var turns: [ConversationTurn] = []
    public private(set) var generation: UInt64 = 0

    public init() {}

    public var currentTurn: ConversationTurn? { turns.last }
    public var turnCount: Int { turns.count }
    public var isMultiTurn: Bool { turns.count > 1 }

    /// Starts a new turn. When `wasWorking` is true (or the latest turn is still `.running`),
    /// marks the previous turn `.superseded` with its partial actions and creates a `.steer` turn.
    @discardableResult
    public mutating func beginTurn(
        goal: String,
        mode: AgentMode,
        wasWorking: Bool,
        previousActions: [String] = [],
        previousMessage: String = "",
        now: Date = Date()
    ) -> TurnLaunchPlan {
        var interruptedGoal: String? = nil
        let isSteer = wasWorking || (turns.last?.status == .running)

        if isSteer, var last = turns.last {
            interruptedGoal = last.goal
            last.status = .superseded
            if !previousActions.isEmpty {
                last.executedActions = previousActions
            }
            let detail = previousMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            last.outcome = detail.isEmpty ? "用户中途修改任务，已立即停止" : "中途切换（停止前：\(detail)）"
            last.finishedAt = now
            turns[turns.count - 1] = last
        }

        let priorContext = buildPriorContext(isSteer: isSteer, interruptedGoal: interruptedGoal)

        generation &+= 1
        let kind: ConversationTurnKind
        if turns.isEmpty {
            kind = .initial
        } else if isSteer {
            kind = .steer
        } else {
            kind = .followUp
        }

        let turn = ConversationTurn(
            index: turns.count + 1,
            generation: generation,
            goal: goal,
            mode: mode,
            kind: kind,
            status: .running,
            startedAt: now
        )
        turns.append(turn)
        if turns.count > Self.maxStoredTurns {
            turns.removeFirst(turns.count - Self.maxStoredTurns)
        }

        return TurnLaunchPlan(
            generation: generation,
            turn: turn,
            interruptedPreviousGoal: interruptedGoal,
            priorContextForModel: priorContext
        )
    }

    /// Commits the final status of a turn if and only if `generation` matches the active run.
    /// Returns false when a superseded/stale run tries to write after a newer turn has started.
    @discardableResult
    public mutating func finishTurn(
        generation runGen: UInt64,
        status: ConversationTurnStatus,
        outcome: String,
        executedActions: [String],
        now: Date = Date()
    ) -> Bool {
        guard runGen == self.generation, let idx = turns.lastIndex(where: { $0.generation == runGen }) else {
            return false
        }
        turns[idx].status = status
        turns[idx].outcome = outcome
        if !executedActions.isEmpty {
            turns[idx].executedActions = executedActions
        }
        turns[idx].finishedAt = now
        return true
    }

    /// Marks the currently running turn as stopped/interrupted (manual stop, Esc, takeover).
    @discardableResult
    public mutating func interruptCurrent(
        reason: String,
        executedActions: [String] = [],
        now: Date = Date()
    ) -> UInt64 {
        if let idx = turns.lastIndex(where: { $0.status == .running }) {
            turns[idx].status = .interrupted
            turns[idx].outcome = reason
            if !executedActions.isEmpty {
                turns[idx].executedActions = executedActions
            }
            turns[idx].finishedAt = now
        }
        generation &+= 1
        return generation
    }

    /// Clears all conversation history and bumps generation to invalidate any in-flight callbacks.
    public mutating func reset() {
        turns.removeAll(keepingCapacity: false)
        generation &+= 1
    }

    /// Read-only preview of prior conversation context for speculative pre-planning.
    public func priorContextPreview() -> String? {
        buildPriorContext(isSteer: false, interruptedGoal: nil)
    }

    private func buildPriorContext(isSteer: Bool, interruptedGoal: String?) -> String? {
        guard !turns.isEmpty else { return nil }
        let recent = turns.suffix(5)
        var lines: [String] = []
        if isSteer, let oldGoal = interruptedGoal {
            lines.append("【重要：用户已中途打断并修改了任务】上一轮「\(oldGoal)」已立即停止，请以本轮最新目标为唯一执行目标。直接基于当前屏幕现状继续，不要再执行旧目标中被取消的部分，也不要重复已完成且仍有效的步骤。")
        } else {
            lines.append("【多轮连续对话上下文】用户正在同一会话中继续下达后续指令，请结合前序轮次已完成的状态与当前最新屏幕继续执行。")
        }
        for t in recent {
            let statusLabel: String
            switch t.status {
            case .completed: statusLabel = "已完成"
            case .superseded: statusLabel = "中途被新指令替换"
            case .interrupted: statusLabel = "已停止"
            case .failed: statusLabel = "未完成"
            case .running: statusLabel = "进行中"
            }
            var entry = "- 第 \(t.index) 轮（\(statusLabel)）：「\(t.goal)」"
            if !t.executedActions.isEmpty {
                let tail = t.executedActions.suffix(4).joined(separator: " → ")
                entry += " | 已执行：\(tail)"
            }
            if !t.outcome.isEmpty {
                let clipped = t.outcome.count > 100 ? String(t.outcome.prefix(100)) + "…" : t.outcome
                entry += " | 结果：\(clipped)"
            }
            lines.append(entry)
        }
        return lines.joined(separator: "\n")
    }
}
