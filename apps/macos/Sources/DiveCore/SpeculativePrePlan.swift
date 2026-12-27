import Foundation
import LiveHarness

/// Defense-in-depth high-risk classifier for Option A speculative pre-planning.
/// Mirrors `VoiceRuntime/duplex_voice/policy.py` so high-risk goals or actions
/// can never enter or be promoted from speculative background pre-planning.
public enum SpeculativeRiskClassifier {
    private static let highRiskGoalPatterns: [String] = [
        "发微信", "发消息", "发邮件", "发给", "发送", "群发",
        "删除", "删掉", "移除", "清空", "卸载", "格式化", "粉碎", "关机", "重启电脑",
        "付款", "支付", "转账", "汇款", "下单", "购买", "结账", "买单",
        "确认付款", "提交订单", "提交表单", "发布", "推送",
        #"rm\s+-[a-z]*rf"#,
        #"\b(delete|remove|send|pay|purchase|transfer|submit|publish|deploy|shutdown|reboot)\b"#
    ]

    public static func normalize(_ text: String) -> String {
        text.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map { String($0).lowercased() }
            .joined()
    }

    public static func isHighRiskGoal(_ goal: String) -> Bool {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        for pattern in highRiskGoalPatterns {
            if pattern.hasPrefix("\\b") || pattern.contains("\\s") {
                if lower.range(of: pattern, options: .regularExpression) != nil {
                    return true
                }
            } else if lower.contains(pattern) {
                return true
            }
        }
        return false
    }

    /// Rejects promotion of any pre-planned action that is sensitive, destructive,
    /// or externally visible (e.g. messaging send, delete, payment, destructive shell).
    public static func isHighRiskAction(
        _ action: AgentAction,
        appName: String,
        windowTitle: String
    ) -> Bool {
        if BurstBrakeGuard.isSensitiveAction(
            action,
            resolvedElementTitle: nil,
            appName: appName,
            windowTitle: windowTitle
        ) {
            return true
        }
        if case .runShell(let cmd) = action {
            if SafetyPolicy.catastrophicShellReason(cmd) != nil {
                return true
            }
            let lower = cmd.lowercased()
            let riskyShell = ["rm ", "curl ", "wget ", "osascript", "git push", "killall", "pkill"]
            if riskyShell.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }
}

public enum SpeculativePlanPayload: Equatable, Sendable {
    case localCommand(AgentAction)
    case streamedLines(
        rawLines: [String],
        parsedActions: [AgentAction],
        tokens: Int,
        latencyMs: Int
    )
}

public struct SpeculativePrePlanSnapshot: Equatable, Sendable {
    public let specID: String
    public let goal: String
    public let normalizedGoal: String
    public let mode: AgentMode
    public let targetAppName: String
    public let targetWindowTitle: String
    public let screenHash: UInt64?
    public let preparedAtMs: Double
    public let freshnessBudgetMs: Double
    public let payload: SpeculativePlanPayload

    public init(
        specID: String,
        goal: String,
        mode: AgentMode,
        targetAppName: String,
        targetWindowTitle: String,
        screenHash: UInt64?,
        preparedAtMs: Double,
        freshnessBudgetMs: Double = 4_000,
        payload: SpeculativePlanPayload
    ) {
        self.specID = specID
        self.goal = goal
        self.normalizedGoal = SpeculativeRiskClassifier.normalize(goal)
        self.mode = mode
        self.targetAppName = targetAppName
        self.targetWindowTitle = targetWindowTitle
        self.screenHash = screenHash
        self.preparedAtMs = preparedAtMs
        self.freshnessBudgetMs = freshnessBudgetMs
        self.payload = payload
    }
}

/// Pure, generation-fenced Option A state machine coordinating zero-side-effect
/// background pre-planning and safe commit promotion.
public struct SpeculativePrePlanCoordinator: Sendable {
    public enum Status: Equatable, Sendable {
        case idle
        case preparing(specID: String, normalizedGoal: String, mode: AgentMode)
        case ready(SpeculativePrePlanSnapshot)
    }

    public enum BeginResult: Equatable, Sendable {
        case accepted(generation: UInt64, supersededSpecID: String?)
        case rejected(reason: String)
    }

    public enum ConsumeResult: Equatable, Sendable {
        case hit(SpeculativePrePlanSnapshot)
        case miss(reason: String)
    }

    public private(set) var status: Status = .idle
    public private(set) var generation: UInt64 = 0
    public let defaultFreshnessBudgetMs: Double

    public init(defaultFreshnessBudgetMs: Double = 4_000) {
        self.defaultFreshnessBudgetMs = defaultFreshnessBudgetMs
    }

    public var activeSpecID: String? {
        switch status {
        case .idle: return nil
        case .preparing(let id, _, _): return id
        case .ready(let snap): return snap.specID
        }
    }

    public func isPreparing(specID: String?, goal: String, mode: AgentMode) -> Bool {
        guard case .preparing(let activeID, let activeNorm, let activeMode) = status else {
            return false
        }
        guard activeMode == mode else { return false }
        if let specID, !specID.isEmpty {
            return activeID == specID
        }
        let norm = SpeculativeRiskClassifier.normalize(goal)
        return !norm.isEmpty && activeNorm == norm
    }

    public mutating func begin(
        specID: String,
        goal: String,
        mode: AgentMode
    ) -> BeginResult {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = SpeculativeRiskClassifier.normalize(trimmed)
        guard !specID.isEmpty, !normalized.isEmpty else {
            return .rejected(reason: "empty_goal")
        }
        if SpeculativeRiskClassifier.isHighRiskGoal(trimmed) {
            _ = cancel(specID: nil, reason: "high_risk_goal")
            return .rejected(reason: "high_risk_goal")
        }
        let prior = activeSpecID
        generation &+= 1
        status = .preparing(specID: specID, normalizedGoal: normalized, mode: mode)
        return .accepted(generation: generation, supersededSpecID: prior)
    }

    @discardableResult
    public mutating func markReady(
        generation expectedGeneration: UInt64,
        snapshot: SpeculativePrePlanSnapshot
    ) -> Bool {
        guard expectedGeneration == generation,
              case .preparing(let activeID, _, _) = status,
              activeID == snapshot.specID else {
            return false
        }
        if SpeculativeRiskClassifier.isHighRiskGoal(snapshot.goal) {
            status = .idle
            return false
        }
        switch snapshot.payload {
        case .localCommand(let action):
            if SpeculativeRiskClassifier.isHighRiskAction(
                action,
                appName: snapshot.targetAppName,
                windowTitle: snapshot.targetWindowTitle
            ) {
                status = .idle
                return false
            }
        case .streamedLines(let rawLines, let actions, _, _):
            guard !rawLines.isEmpty, !actions.isEmpty else {
                status = .idle
                return false
            }
            for action in actions {
                if SpeculativeRiskClassifier.isHighRiskAction(
                    action,
                    appName: snapshot.targetAppName,
                    windowTitle: snapshot.targetWindowTitle
                ) {
                    status = .idle
                    return false
                }
            }
        }
        status = .ready(snapshot)
        return true
    }

    @discardableResult
    public mutating func cancel(specID: String?, reason: String = "cancelled") -> String? {
        guard let currentID = activeSpecID else { return nil }
        if let specID, !specID.isEmpty, specID != currentID {
            return nil
        }
        generation &+= 1
        status = .idle
        return currentID
    }

    /// Validates all 5 Option A safety invariants before promoting a pre-planned Step 1.
    /// Always consumes/clears the stored pre-plan so it can never be replayed twice.
    public mutating func consumeIfValid(
        specID: String?,
        goal: String,
        mode: AgentMode,
        currentAppName: String?,
        currentScreenHash: UInt64?,
        nowMs: Double
    ) -> ConsumeResult {
        guard case .ready(let snapshot) = status else {
            return .miss(reason: "not_ready")
        }
        status = .idle
        generation &+= 1

        if SpeculativeRiskClassifier.isHighRiskGoal(goal) {
            return .miss(reason: "high_risk_goal")
        }
        guard snapshot.mode == mode else {
            return .miss(reason: "mode_mismatch")
        }
        let targetNorm = SpeculativeRiskClassifier.normalize(goal)
        let idMatches = (specID != nil && !specID!.isEmpty && specID == snapshot.specID)
        let goalMatches = (!targetNorm.isEmpty && targetNorm == snapshot.normalizedGoal)
        guard goalMatches && (specID == nil || specID!.isEmpty || idMatches) else {
            return .miss(reason: "goal_or_id_mismatch")
        }
        let ageMs = max(0, nowMs - snapshot.preparedAtMs)
        guard ageMs <= snapshot.freshnessBudgetMs else {
            return .miss(reason: "stale_preplan")
        }

        switch snapshot.payload {
        case .localCommand(let action):
            if SpeculativeRiskClassifier.isHighRiskAction(
                action,
                appName: currentAppName ?? snapshot.targetAppName,
                windowTitle: snapshot.targetWindowTitle
            ) {
                return .miss(reason: "high_risk_action")
            }
            return .hit(snapshot)

        case .streamedLines(_, let actions, _, _):
            if let currentAppName, !currentAppName.isEmpty,
               !snapshot.targetAppName.isEmpty,
               currentAppName.caseInsensitiveCompare(snapshot.targetAppName) != .orderedSame {
                return .miss(reason: "app_drifted")
            }
            if let expectedHash = snapshot.screenHash,
               let liveHash = currentScreenHash,
               expectedHash != liveHash {
                return .miss(reason: "screen_drifted")
            }
            for action in actions {
                if SpeculativeRiskClassifier.isHighRiskAction(
                    action,
                    appName: currentAppName ?? snapshot.targetAppName,
                    windowTitle: snapshot.targetWindowTitle
                ) {
                    return .miss(reason: "high_risk_action")
                }
            }
            return .hit(snapshot)
        }
    }
}
