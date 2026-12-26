import Foundation

/// User choices shared by host applications. Device identifiers and capture settings
/// are deliberately kept out of the task policy.
public struct TaskPolicy: Equatable, Sendable {
    public let mode: AgentMode
    public let decisionMode: DecisionMode
    public let reflectMode: ReflectMode
    public let useComputerMemory: Bool
    public let maxSteps: Int?

    public init(mode: AgentMode, decisionMode: DecisionMode = .automatic,
                reflectMode: ReflectMode = .onDemand, useComputerMemory: Bool = false,
                maxSteps: Int? = nil) {
        self.mode = mode
        self.decisionMode = decisionMode
        self.reflectMode = reflectMode
        self.useComputerMemory = useComputerMemory
        self.maxSteps = maxSteps
    }

    public func resolve(profile: DeviceProfile, evidence: ObservationEvidence) -> StepCapabilities {
        guard evidence.hasImage || evidence.hasControls else { return .paused }
        guard mode == .act, profile.input != .none, evidence.inputAvailable else { return .guide }
        if evidence.hasControls && profile.input == .native {
            return .controls
        }
        return evidence.hasImage ? .visual : .guide
    }
}

/// Static upper bound. Hardware input never implies access to native control handles.
public struct DeviceProfile: Equatable, Sendable {
    public enum Input: Sendable { case none, native, external }
    public let input: Input
    public init(input: Input) { self.input = input }
}

/// Recomputed per observation. Availability is separate from user authorization.
public struct ObservationEvidence: Equatable, Sendable {
    public let hasImage: Bool
    public let hasControls: Bool
    public let inputAvailable: Bool

    public init(hasImage: Bool, hasControls: Bool, inputAvailable: Bool) {
        self.hasImage = hasImage
        self.hasControls = hasControls
        self.inputAvailable = inputAvailable
    }
}

/// Coarse execution limits. A device must still check each target, focus and consent
/// before dispatch. Neither a screenshot nor a control list proves writability.
public enum StepCapabilities: Sendable {
    case paused, guide, visual, controls

    public var allowsInput: Bool { self == .controls || self == .visual }
    public var allowsChaining: Bool { self == .controls }
    public var needsFreshImage: Bool { self == .visual || self == .guide }
}

/// Only the device adapter knows how to validate live targets and release held input.
/// Never send its context (e.g. an AX handle) to a planner.
@MainActor
public protocol DeviceActionExecuting<Context>: AnyObject {
    associatedtype Context
    func perform(_ action: AgentAction, in context: Context, validate: () throws -> Void) async throws
    func emergencyReleaseAllHeldInputs()
}

public enum DispatchRejection: LocalizedError, Equatable {
    case inputUnavailable, freshObservationRequired

    public var errorDescription: String? {
        switch self {
        case .inputUnavailable: return "当前设备不允许输入，请检查授权或切换到指引模式。"
        case .freshObservationRequired: return "画面需要重新确认，已停止后续操作。"
        }
    }
}

extension StepCapabilities {
    @MainActor
    public func dispatch<Executor: DeviceActionExecuting>(
        _ action: AgentAction, to executor: Executor, context: Executor.Context,
        chained: Bool, validate: () throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard allowsInput else { throw DispatchRejection.inputUnavailable }
        guard !chained || allowsChaining else { throw DispatchRejection.freshObservationRequired }
        try await executor.perform(action, in: context, validate: validate)
    }
}
