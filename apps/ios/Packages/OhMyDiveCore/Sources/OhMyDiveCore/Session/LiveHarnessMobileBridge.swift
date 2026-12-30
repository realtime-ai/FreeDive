import Foundation
import LiveHarness

public enum MobileDispatchError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedAction(String)
    case approvalRequired(ApprovalRequest)
    case hardwareUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedAction(summary):
            return "iOS / ESP32 不支持桌面专属动作「\(summary)」，已拒绝下发。"
        case let .approvalRequired(req):
            return "高危操作「\(req.actionSummary)」等待人工确认（\(req.category.title)）。"
        case let .hardwareUnavailable(reason):
            return reason
        }
    }
}

/// 移动端单步执行上下文（只在 iOS 设备端有效，不透传给云端规划器）。
public struct MobileExecutionContext: Sendable {
    public let mode: OperatingMode
    public let orientation: ScreenOrientation
    public let appName: String
    public let screenContext: String
    public let bypassSafety: Bool

    public init(
        mode: OperatingMode,
        orientation: ScreenOrientation = .portrait,
        appName: String = "iOS",
        screenContext: String = "",
        bypassSafety: Bool = false
    ) {
        self.mode = mode
        self.orientation = orientation
        self.appName = appName
        self.screenContext = screenContext
        self.bypassSafety = bypassSafety
    }
}

/// 将共享 `LiveHarness.AgentAction` 翻译并安全执行到 iOS / ESP32 硬件通道的适配器：
/// - 严格实现 `LiveHarness.DeviceActionExecuting`
/// - 拒绝桌面专属动作（shell / openApp / 右键 / AX 控件编号点击）
/// - 在下发硬件前执行 `SafetyGuard` 高危拦截，并与 `StepCapabilities` 的单步门禁协同
@MainActor
public final class MobileActionExecutor: DeviceActionExecuting {
    public typealias Context = MobileExecutionContext

    private var hardwareActuator: any HardwareActuator
    private let demoActuator: MockHardwareActuator
    private var safetyLevel: SafetyLevel
    public private(set) var lastReceipt: ActionReceipt?

    public init(
        hardwareActuator: any HardwareActuator,
        demoActuator: MockHardwareActuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 12),
        safetyLevel: SafetyLevel = .highRiskOnly
    ) {
        self.hardwareActuator = hardwareActuator
        self.demoActuator = demoActuator
        self.safetyLevel = safetyLevel
    }

    public func replaceHardwareActuator(_ actuator: any HardwareActuator) {
        self.hardwareActuator = actuator
    }

    public func setSafetyLevel(_ level: SafetyLevel) {
        self.safetyLevel = level
    }

    /// 把 `LiveHarness.AgentAction`（0...1000 归一化网格）映射为 `HardwareAction`（0.0...1.0）。
    /// 任何桌面专属或依赖 AX 控件编号的动作一律拒绝。
    public nonisolated static func translate(
        _ action: AgentAction,
        textInputStrategy: TextInputStrategy = .hidUnicode
    ) throws -> HardwareAction {
        switch action {
        case let .click(nil, x?, y?, label):
            guard (0...1000).contains(x), (0...1000).contains(y) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
            return .tap(
                xNorm: Double(x) / 1000.0,
                yNorm: Double(y) / 1000.0,
                label: label.isEmpty ? nil : label
            )

        case let .drag(fromX, fromY, toX, toY, _):
            guard (0...1000).contains(fromX), (0...1000).contains(fromY),
                  (0...1000).contains(toX), (0...1000).contains(toY) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
            return .swipe(
                fromX: Double(fromX) / 1000.0,
                fromY: Double(fromY) / 1000.0,
                toX: Double(toX) / 1000.0,
                toY: Double(toY) / 1000.0,
                durationMs: 180
            )

        case let .scroll(direction, _, x, y):
            let cx = min(max(Double(x ?? 500) / 1000.0, 0.15), 0.85)
            let cy = min(max(Double(y ?? 500) / 1000.0, 0.20), 0.80)
            switch direction {
            case .down:
                return .swipe(fromX: cx, fromY: min(0.82, cy + 0.24), toX: cx, toY: max(0.18, cy - 0.24), durationMs: 180)
            case .up:
                return .swipe(fromX: cx, fromY: max(0.18, cy - 0.24), toX: cx, toY: min(0.82, cy + 0.24), durationMs: 180)
            case .left:
                return .swipe(fromX: min(0.85, cx + 0.26), fromY: cy, toX: max(0.15, cx - 0.26), toY: cy, durationMs: 170)
            case .right:
                return .swipe(fromX: max(0.15, cx - 0.26), fromY: cy, toX: min(0.85, cx + 0.26), toY: cy, durationMs: 170)
            }

        case let .type(text, nil, nil, nil, _):
            return .typeText(text: text, strategy: textInputStrategy)

        case let .hotkey(key, modifiers):
            let keys = modifiers + [key]
            guard !keys.isEmpty else {
                throw MobileDispatchError.unsupportedAction(action.shortDescription)
            }
            if keys.map({ $0.lowercased() }) == ["home"] {
                return .home
            }
            return .hotkey(keys: keys)

        default:
            throw MobileDispatchError.unsupportedAction(action.shortDescription)
        }
    }

    public func perform(_ action: AgentAction, in context: MobileExecutionContext, validate: () throws -> Void) async throws {
        guard context.mode.supportsAutomatedInput else {
            throw DispatchRejection.inputUnavailable
        }
        let hwAction = try Self.translate(action)
        let targetLabel: String? = {
            if case let .click(_, _, _, label) = action, !label.isEmpty { return label }
            return nil
        }()
        if !context.bypassSafety,
           let approval = SafetyGuard(level: safetyLevel).evaluate(
            action: hwAction,
            targetLabel: targetLabel,
            screenContext: context.screenContext,
            appName: context.appName
           ) {
            throw MobileDispatchError.approvalRequired(approval)
        }

        try validate()

        let runner: any HardwareActuator = context.mode == .hardware ? hardwareActuator : demoActuator
        let receipt = try await runner.execute(hwAction)
        lastReceipt = receipt
    }

    public func emergencyReleaseAllHeldInputs() {
        let hw = hardwareActuator
        let demo = demoActuator
        Task {
            await hw.emergencyStop()
            await demo.emergencyStop()
        }
    }
}

/// 将共享 `LiveHarness` 核心（策略、多轮改口、置顶进度板、无控件树看门狗）封装给 iOS 宿主使用。
public struct MobileHarnessCoordinator: Sendable {
    public private(set) var session = MultiTurnSession()
    public private(set) var board: ProgressBoard?
    public private(set) var watchdog = ProgressWatchdog()

    public init(watchdogConfig: ProgressWatchdog.Config = ProgressWatchdog.Config()) {
        self.watchdog = ProgressWatchdog(config: watchdogConfig)
    }

    /// 按当前 iOS 模式、实时画面与 ESP32 硬件就绪状态计算本步能力：
    /// - 副驾模式永远为 `.guide`（或无画面时 `.paused`）
    /// - ESP32 未连接/未校准/已急停时自动降级为 `.guide`，绝不越权执行
    /// - 即使 ESP32 完全就绪，由于 iOS 无原生控件树且经外设输入，最多只到 `.visual`（`allowsChaining == false`，强制单步看图）
    public func resolveCapabilities(
        mode: OperatingMode,
        hasFrame: Bool,
        hardwareInputReady: Bool
    ) -> StepCapabilities {
        let policy = TaskPolicy(mode: mode.supportsAutomatedInput ? .act : .guide)
        let profile = DeviceProfile(input: mode.supportsAutomatedInput ? .external : .none)
        let evidence = ObservationEvidence(
            hasImage: hasFrame,
            hasControls: false,
            inputAvailable: mode == .demo ? true : hardwareInputReady
        )
        return policy.resolve(profile: profile, evidence: evidence)
    }

    @discardableResult
    public mutating func beginTurn(
        goal: String,
        mode: OperatingMode,
        wasWorking: Bool,
        previousActions: [String] = [],
        previousMessage: String = ""
    ) -> TurnLaunchPlan {
        let agentMode: AgentMode = mode.supportsAutomatedInput ? .act : .guide
        let plan = session.beginTurn(
            goal: goal,
            mode: agentMode,
            wasWorking: wasWorking,
            previousActions: previousActions,
            previousMessage: previousMessage
        )
        if var existing = board, !wasWorking {
            existing.updateGoal(goal)
            board = existing
        } else {
            board = ProgressBoard(goal: goal, initialPhase: mode == .hardware ? "等待 ESP32 伴侣执行" : "实时看屏辅助中")
        }
        watchdog.resetAfterHumanIntervention()
        return plan
    }

    @discardableResult
    public mutating func recordExecutedStep(
        generation: UInt64,
        action: AgentAction,
        screenHash: UInt64,
        appName: String,
        succeeded: Bool
    ) -> ProgressWatchdog.Verdict {
        guard generation == session.generation else { return .healthy }
        let milestone = board?.recordStepOutcome(
            actions: [action],
            summary: action.shortDescription,
            appName: appName,
            windowTitle: ""
        ) ?? false
        // iOS 无控件树，controlFingerprint 始终传 nil，依靠画面变化 + 动作差异 + 失败次数判定停滞
        return watchdog.evaluate(ProgressObservation(
            screenHash: screenHash,
            controlFingerprint: nil,
            actionKey: action.fingerprint,
            actionSummary: action.shortDescription,
            actionSucceeded: succeeded,
            milestoneAdvanced: milestone
        ))
    }

    @discardableResult
    public mutating func finishTurn(
        generation: UInt64,
        status: ConversationTurnStatus,
        outcome: String,
        executedActions: [String]
    ) -> Bool {
        session.finishTurn(
            generation: generation,
            status: status,
            outcome: outcome,
            executedActions: executedActions
        )
    }

    @discardableResult
    public mutating func interruptCurrent(reason: String, executedActions: [String] = []) -> UInt64 {
        session.interruptCurrent(reason: reason, executedActions: executedActions)
    }
}
