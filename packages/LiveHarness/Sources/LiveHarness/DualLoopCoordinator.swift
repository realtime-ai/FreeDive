import Foundation

public enum SlowVerdict: String, Codable, Equatable, Sendable {
    case onTrack = "on_track"
    case correct = "correct"
    case done = "done"
    case abort = "abort"
}

public struct SlowDirective: Equatable, Sendable {
    public let verdict: SlowVerdict
    public let plan: String?
    public let hint: String?
    public let reason: String
    public let reflectedStep: Int
    public let version: Int

    public init(verdict: SlowVerdict, plan: String?, hint: String?, reason: String,
                reflectedStep: Int, version: Int) {
        self.verdict = verdict
        self.plan = plan
        self.hint = hint
        self.reason = reason
        self.reflectedStep = reflectedStep
        self.version = version
    }
}

public struct ReflectionRequest: Sendable {
    public let goal: String
    public let mode: AgentMode
    public let appName: String
    public let windowTitle: String
    public let elements: [WindowElement]
    public let history: [String]
    public let currentPlan: String?
    public let stepIndex: Int
    public let lastActionSummary: String?
    public let triggerReason: String
    public let beforeJPEG: Data?
    public let afterJPEG: Data

    public init(goal: String, mode: AgentMode, appName: String, windowTitle: String,
                elements: [WindowElement], history: [String], currentPlan: String?,
                stepIndex: Int, lastActionSummary: String?, triggerReason: String,
                beforeJPEG: Data?, afterJPEG: Data) {
        self.goal = goal
        self.mode = mode
        self.appName = appName
        self.windowTitle = windowTitle
        self.elements = elements
        self.history = history
        self.currentPlan = currentPlan
        self.stepIndex = stepIndex
        self.lastActionSummary = lastActionSummary
        self.triggerReason = triggerReason
        self.beforeJPEG = beforeJPEG
        self.afterJPEG = afterJPEG
    }
}

public struct ReflectionResult: Equatable, Sendable {
    public let verdict: SlowVerdict
    public let plan: String?
    public let hint: String?
    public let reason: String
    public let promptTokens: Int
    public let completionTokens: Int
    public let model: String

    public init(verdict: SlowVerdict, plan: String?, hint: String?, reason: String,
                promptTokens: Int, completionTokens: Int, model: String) {
        self.verdict = verdict
        self.plan = plan
        self.hint = hint
        self.reason = reason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.model = model
    }
}

/// Coordinates concurrent System 1 (Fast Actor) and System 2 (Background Slow Planner/Reflector)
/// without allowing race conditions, stale overrides, or unbounded request pile-ups.
public struct DualLoopState: Sendable {
    public private(set) var currentStep: Int = 0
    public private(set) var plan: String?
    public private(set) var planVersion: Int = 0
    public private(set) var inFlightStep: Int?
    private var queuedRequest: ReflectionRequest?
    private var pendingDirective: SlowDirective?

    public init() {}

    public var isReflecting: Bool { inFlightStep != nil }
    public var hasPendingDirective: Bool { pendingDirective != nil }

    public mutating func advanceFastStep(to step: Int) {
        currentStep = max(currentStep, step)
    }

    /// Starts a reflection immediately if System 2 is idle; otherwise coalesces it
    /// (keeping only the freshest snapshot) so background calls never pile up.
    public mutating func enqueueReflection(_ request: ReflectionRequest) -> ReflectionRequest? {
        if inFlightStep == nil {
            inFlightStep = request.stepIndex
            return request
        }
        queuedRequest = request
        return nil
    }

    public mutating func completeReflection(
        result: ReflectionResult,
        forStep reflectedStep: Int
    ) -> (accepted: Bool, directive: SlowDirective?, nextQueued: ReflectionRequest?) {
        inFlightStep = nil

        let next: ReflectionRequest?
        if let queued = queuedRequest {
            queuedRequest = nil
            inFlightStep = queued.stepIndex
            next = queued
        } else {
            next = nil
        }

        // Discard stale reflections if Fast Actor has already progressed far ahead,
        // unless System 2 is issuing a terminal abort.
        let lag = currentStep - reflectedStep
        if lag > 2 && result.verdict != .abort {
            return (false, nil, next)
        }

        if let updatedPlan = result.plan, !updatedPlan.isEmpty {
            plan = updatedPlan
            planVersion += 1
        } else {
            planVersion += 1
        }

        let directive = SlowDirective(
            verdict: result.verdict,
            plan: result.plan,
            hint: result.hint,
            reason: result.reason,
            reflectedStep: reflectedStep,
            version: planVersion
        )

        // Prioritize terminal / corrective directives over a plain onTrack update.
        if let existing = pendingDirective,
           existing.verdict != .onTrack,
           directive.verdict == .onTrack {
            return (true, directive, next)
        }

        pendingDirective = directive
        return (true, directive, next)
    }

    public mutating func failReflection() -> ReflectionRequest? {
        inFlightStep = nil
        if let queued = queuedRequest {
            queuedRequest = nil
            inFlightStep = queued.stepIndex
            return queued
        }
        return nil
    }

    public mutating func consumeDirective() -> SlowDirective? {
        defer { pendingDirective = nil }
        return pendingDirective
    }
}
