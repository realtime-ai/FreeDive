import LiveHarness
import Foundation

public struct CaptureStats: Equatable, Sendable {
    public var fps: Int = 8
    public var totalFrames: Int = 0
    public var significantFrames: Int = 0
    public var skippedFrames: Int = 0
    public var lastChangeRatio: Double = 0

    public init(fps: Int = 8, totalFrames: Int = 0, significantFrames: Int = 0,
                skippedFrames: Int = 0, lastChangeRatio: Double = 0) {
        self.fps = fps
        self.totalFrames = totalFrames
        self.significantFrames = significantFrames
        self.skippedFrames = skippedFrames
        self.lastChangeRatio = lastChangeRatio
    }
}

public struct StepRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let summary: String
    public let thought: String
    public let path: DecisionPath?
    public let latencyMs: Int?
    /// Time spent waiting for the next significant frame (4 FPS stream).
    public let waitMs: Int?
    /// Time spent executing the action (input + post-action settle).
    public let executeMs: Int?

    public init(id: UUID = UUID(), index: Int, summary: String, thought: String = "",
                path: DecisionPath? = nil, latencyMs: Int? = nil,
                waitMs: Int? = nil, executeMs: Int? = nil) {
        self.id = id
        self.index = index
        self.summary = summary
        self.thought = thought
        self.path = path
        self.latencyMs = latencyMs
        self.waitMs = waitMs
        self.executeMs = executeMs
    }
}

/// Accumulated time breakdown for one task run.
public struct TimingSummary: Equatable, Sendable {
    public var totalMs: Int = 0
    public var steps: Int = 0
    public var waitMs: Int = 0
    public var decideMs: Int = 0
    public var executeMs: Int = 0

    public init() {}

    public var avgStepMs: Int { steps > 0 ? totalMs / steps : 0 }
    public var avgDecideMs: Int { steps > 0 ? decideMs / steps : 0 }

    /// One compact line, e.g. "总 8.4s（等待 1.2s · 决策 4.1s · 执行 2.3s）".
    public var summaryLine: String {
        func sec(_ ms: Int) -> String { String(format: "%.1fs", Double(ms) / 1000.0) }
        guard steps > 0 else { return "" }
        return "总 \(sec(totalMs))（等待 \(sec(waitMs)) · 决策 \(sec(decideMs)) · 执行 \(sec(executeMs))）"
    }
}

public struct ConfirmationRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let action: AgentAction
    public let reason: String
    public let targetLabel: String

    public init(id: UUID = UUID(), action: AgentAction, reason: String, targetLabel: String) {
        self.id = id
        self.action = action
        self.reason = reason
        self.targetLabel = targetLabel
    }
}

public enum TaskEvent: Equatable, Sendable {
    case observing(String, appName: String)
    case thinking(DecisionPath, String)
    case acting(step: Int, maxSteps: Int, action: String, thought: String, path: DecisionPath)
    case guiding(step: Int, maxSteps: Int, instruction: String, path: DecisionPath)
    case completedStep(StepRecord, tokens: Int)
    case planUpdated(String)
    case progressBoardUpdated(ProgressBoardSnapshot)
    case slowStatus(active: Bool, message: String?)
    case reflectionNote(StepRecord, tokens: Int)
    case captureStats(CaptureStats)
    case requestConfirmation(ConfirmationRequest)
    case resolvedConfirmation
    case completed(String)
    case suspended(String)
    case failed(String)
    case interrupted(String)
    case timing(TimingSummary)
}

/// Strictly versioned task state machine: only events bearing the active task's UUID
/// are accepted, guaranteeing stale async responses from stopped runs cannot corrupt UI.
public struct TaskSessionState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case observing
        case thinkingFast
        case thinkingSlow
        case acting
        case guiding
        case confirming
        case completed
        case suspended
        case failed
        case interrupted
    }

    public private(set) var phase: Phase = .idle
    public private(set) var activeID: UUID?
    public private(set) var message: String = ""
    public private(set) var thought: String = ""
    public private(set) var activeApp: String = ""
    public private(set) var plan: String?
    public private(set) var progressBoard: ProgressBoardSnapshot?
    public private(set) var slowReflecting: Bool = false
    public private(set) var slowStatusText: String?
    public private(set) var step: Int = 0
    /// 0 means unlimited continuous execution.
    public private(set) var maxSteps: Int = 0
    public private(set) var lastPath: DecisionPath?
    public private(set) var history: [StepRecord] = []
    public private(set) var totalTokens: Int = 0
    public private(set) var captureStats = CaptureStats()
    public private(set) var timing = TimingSummary()
    public private(set) var pendingConfirmation: ConfirmationRequest?

    public init() {}

    public var isActive: Bool { activeID != nil }
    public var hasResult: Bool {
        switch phase {
        case .completed, .suspended, .failed, .interrupted: return true
        default: return false
        }
    }

    public mutating func start(maxSteps: Int = 0, message: String = "正在捕捉目标窗口…") -> UUID? {
        guard activeID == nil else { return nil }
        self = TaskSessionState()
        let id = UUID()
        self.activeID = id
        self.maxSteps = maxSteps
        self.phase = .observing
        self.message = message
        return id
    }

    public mutating func reset() {
        guard activeID == nil else { return }
        self = TaskSessionState()
    }

    public mutating func receive(_ event: TaskEvent, from id: UUID) {
        guard activeID == id else { return }
        switch event {
        case .observing(let text, let appName):
            phase = .observing
            message = text
            if !appName.isEmpty { activeApp = appName }
            pendingConfirmation = nil

        case .thinking(let path, let text):
            lastPath = path
            phase = .thinkingFast
            message = text
            pendingConfirmation = nil

        case .acting(let step, let maxSteps, let action, let thought, let path):
            self.step = step
            self.maxSteps = maxSteps
            self.phase = .acting
            self.message = action
            self.thought = thought
            self.lastPath = path
            self.pendingConfirmation = nil

        case .guiding(let step, let maxSteps, let instruction, let path):
            self.step = step
            self.maxSteps = maxSteps
            self.phase = .guiding
            self.message = instruction
            self.lastPath = path
            self.pendingConfirmation = nil

        case .completedStep(let record, let tokens):
            history.append(record)
            if history.count > 200 {
                history.removeFirst(history.count - 200)
            }
            totalTokens += tokens
            if let path = record.path { lastPath = path }

        case .planUpdated(let plan):
            self.plan = plan

        case .progressBoardUpdated(let board):
            self.progressBoard = board

        case .slowStatus(let active, let text):
            self.slowReflecting = active
            self.slowStatusText = active ? text : nil

        case .reflectionNote(let record, let tokens):
            self.history.append(record)
            self.totalTokens += tokens

        case .captureStats(let stats):
            self.captureStats = stats

        case .timing(let summary):
            self.timing = summary

        case .requestConfirmation(let req):
            self.phase = .confirming
            self.pendingConfirmation = req
            self.message = req.reason

        case .resolvedConfirmation:
            self.pendingConfirmation = nil

        case .completed(let summary):
            activeID = nil
            pendingConfirmation = nil
            slowReflecting = false
            slowStatusText = nil
            phase = .completed
            message = summary.isEmpty ? "任务已完成" : summary

        case .suspended(let reason):
            activeID = nil
            pendingConfirmation = nil
            slowReflecting = false
            slowStatusText = nil
            phase = .suspended
            message = reason.isEmpty ? "任务因持续无进展已暂停，等待你介入后继续" : reason

        case .failed(let reason):
            activeID = nil
            pendingConfirmation = nil
            slowReflecting = false
            slowStatusText = nil
            phase = .failed
            message = reason

        case .interrupted(let reason):
            activeID = nil
            pendingConfirmation = nil
            slowReflecting = false
            slowStatusText = nil
            phase = .interrupted
            message = reason
        }
    }
}
