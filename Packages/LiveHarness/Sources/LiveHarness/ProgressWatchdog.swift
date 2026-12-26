import Foundation

/// Observation of one executed or evaluated step fed into `ProgressWatchdog`.
public struct ProgressObservation: Equatable, Sendable {
    public let screenHash: UInt64
    public let controlFingerprint: UInt64?
    public let actionKey: String
    public let actionSummary: String
    public let actionSucceeded: Bool
    public let milestoneAdvanced: Bool
    public let isDistinctCreativeOrShellAction: Bool
    public let isScrollAction: Bool
    public let nowMs: Double

    public init(
        screenHash: UInt64,
        controlFingerprint: UInt64?,
        actionKey: String,
        actionSummary: String,
        actionSucceeded: Bool = true,
        milestoneAdvanced: Bool = false,
        isDistinctCreativeOrShellAction: Bool = false,
        isScrollAction: Bool = false,
        nowMs: Double = 0
    ) {
        self.screenHash = screenHash
        self.controlFingerprint = controlFingerprint
        self.actionKey = actionKey
        self.actionSummary = actionSummary
        self.actionSucceeded = actionSucceeded
        self.milestoneAdvanced = milestoneAdvanced
        self.isDistinctCreativeOrShellAction = isDistinctCreativeOrShellAction
        self.isScrollAction = isScrollAction
        self.nowMs = nowMs
    }
}

/// Replaces fixed step ceilings with a semantic progress watchdog:
/// - Tracks real forward progress across visual state, AX control tree, and milestones.
/// - Detects subtle long-run failure modes missed by per-step duplicate checks:
///   1. Ping-pong / oscillating loops (A -> B -> A -> B or 3-state cycles)
///   2. Frozen AX / stagnant UI hidden behind animated spinners, clocks, or blinking cursors
///   3. Repeated failing actions/commands without advancing the goal
/// - Responds in two tiers:
///   1. `switchStrategy`: injects a strategy-pivot directive and triggers reflection (up to `maxStrategySwitches`).
///   2. `suspendForHuman`: pauses the run gracefully and calls the user instead of burning tokens indefinitely.
public struct ProgressWatchdog: Sendable {
    public enum Verdict: Equatable, Sendable {
        case healthy
        case switchStrategy(directive: String, reason: String, attempt: Int)
        case suspendForHuman(reason: String, summary: String)
    }

    public struct Config: Equatable, Sendable {
        /// Consecutive non-progressing steps before triggering the first strategy switch.
        public var noProgressThreshold: Int
        /// Runway steps granted after a strategy switch before escalating again.
        public var postSwitchGraceSteps: Int
        /// Number of automatic strategy switches allowed before suspending for human intervention.
        public var maxStrategySwitches: Int
        /// Consecutive failing actions (e.g. non-zero shell exit / recoverable errors) before intervening.
        public var consecutiveFailureThreshold: Int
        /// Consecutive steps with identical AX tree (even if visual hash jitters from animation/clock).
        public var frozenAXThreshold: Int
        /// Optional wall-clock limit (ms) with zero progress while actively executing steps.
        public var maxStalledDurationMs: Double?

        public init(
            noProgressThreshold: Int = 5,
            postSwitchGraceSteps: Int = 4,
            maxStrategySwitches: Int = 2,
            consecutiveFailureThreshold: Int = 4,
            frozenAXThreshold: Int = 7,
            maxStalledDurationMs: Double? = 180_000
        ) {
            self.noProgressThreshold = max(2, noProgressThreshold)
            self.postSwitchGraceSteps = max(2, postSwitchGraceSteps)
            self.maxStrategySwitches = max(1, maxStrategySwitches)
            self.consecutiveFailureThreshold = max(2, consecutiveFailureThreshold)
            self.frozenAXThreshold = max(3, frozenAXThreshold)
            self.maxStalledDurationMs = maxStalledDurationMs
        }
    }

    private struct StateSignature: Hashable, Sendable {
        let screenHash: UInt64
        let controlFingerprint: UInt64?
    }

    public let config: Config
    public private(set) var noProgressStreak: Int = 0
    public private(set) var frozenAXStreak: Int = 0
    public private(set) var consecutiveFailureStreak: Int = 0
    public private(set) var strategySwitchCount: Int = 0
    public private(set) var totalObservedSteps: Int = 0

    private var recentStates: [StateSignature] = []
    private var recentActionKeys: [String] = []
    private var recentFailedSummaries: [String] = []
    private var lastControlFingerprint: UInt64?
    private var lastProgressMs: Double?
    private var consecutiveNovelStates: Int = 0
    private var stepsSinceLastSwitch: Int = 0
    private var awaitingPostSwitchRecovery: Bool = false

    public init(config: Config = Config()) {
        self.config = config
    }

    /// Deterministic lightweight fingerprint of the current app, window title, focus, and visible AX controls.
    public static func controlFingerprint(
        appName: String,
        windowTitle: String,
        focusedField: String?,
        elements: [WindowElement]
    ) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        func mix(_ str: String) {
            for b in str.utf8 {
                hash ^= UInt64(b)
                hash &*= 1099511628211
            }
            hash ^= 0xFF
            hash &*= 1099511628211
        }
        mix(appName)
        mix(windowTitle)
        mix(focusedField ?? "")
        // Include up to 24 top elements (role + title + value) so tiny coordinate jitter doesn't break stability.
        for el in elements.prefix(24) {
            mix(el.role)
            mix(el.title)
            mix(el.value)
        }
        return hash
    }

    /// Resets stagnation state cleanly after the human intervenes (co-pilot yield or steer).
    public mutating func resetAfterHumanIntervention(nowMs: Double? = nil) {
        noProgressStreak = 0
        frozenAXStreak = 0
        consecutiveFailureStreak = 0
        strategySwitchCount = 0
        consecutiveNovelStates = 0
        stepsSinceLastSwitch = 0
        awaitingPostSwitchRecovery = false
        recentStates.removeAll(keepingCapacity: true)
        recentActionKeys.removeAll(keepingCapacity: true)
        recentFailedSummaries.removeAll(keepingCapacity: true)
        lastControlFingerprint = nil
        if let nowMs { lastProgressMs = nowMs }
    }

    /// Evaluates the latest step and returns whether execution is making real progress,
    /// needs a strategy pivot, or should suspend and call the human.
    public mutating func evaluate(_ obs: ProgressObservation) -> Verdict {
        totalObservedSteps += 1
        if lastProgressMs == nil, obs.nowMs > 0 {
            lastProgressMs = obs.nowMs
        }
        if awaitingPostSwitchRecovery {
            stepsSinceLastSwitch += 1
        }

        let sig = StateSignature(screenHash: obs.screenHash, controlFingerprint: obs.controlFingerprint)
        let seenRecently = recentStates.contains(sig)
        let controlsChanged = lastControlFingerprint != nil && obs.controlFingerprint != nil && lastControlFingerprint != obs.controlFingerprint
        let isFirstStep = recentStates.isEmpty

        // Track consecutive AX freeze (catches animated spinner/clock pages where screenHash jitters).
        if let fingerprint = obs.controlFingerprint, fingerprint == lastControlFingerprint && !obs.milestoneAdvanced && !obs.isDistinctCreativeOrShellAction && !obs.isScrollAction {
            frozenAXStreak += 1
        } else {
            frozenAXStreak = 0
        }
        lastControlFingerprint = obs.controlFingerprint

        // Track consecutive action failures.
        if !obs.actionSucceeded {
            consecutiveFailureStreak += 1
            if !obs.actionSummary.isEmpty {
                recentFailedSummaries.append(obs.actionSummary)
                if recentFailedSummaries.count > 4 {
                    recentFailedSummaries.removeFirst(recentFailedSummaries.count - 4)
                }
            }
        } else {
            consecutiveFailureStreak = 0
        }

        recentStates.append(sig)
        if recentStates.count > 12 {
            recentStates.removeFirst(recentStates.count - 12)
        }
        recentActionKeys.append(obs.actionKey)
        if recentActionKeys.count > 12 {
            recentActionKeys.removeFirst(recentActionKeys.count - 12)
        }

        // Determine if this step represents genuine forward progress.
        let oscillationDetected = !obs.milestoneAdvanced && !obs.isDistinctCreativeOrShellAction && detectOscillation()
        // On image-only devices, require both new frames and changes of action.
        // Repeating one click against a spinner must not restore the retry budget.
        let visualProgress = obs.controlFingerprint == nil && !seenRecently
            && !obs.actionKey.isEmpty && obs.actionKey != recentActionKeys.dropLast().last
        let structuralProgress = visualProgress || obs.milestoneAdvanced || obs.isDistinctCreativeOrShellAction || controlsChanged || obs.isScrollAction
        let genuineProgress: Bool = {
            if !obs.actionSucceeded { return false }
            if obs.milestoneAdvanced { return true }
            if obs.isDistinctCreativeOrShellAction { return true }
            if oscillationDetected { return false }
            if isFirstStep { return true }
            if !seenRecently {
                // If AX changed or it's a scroll/visual move without frozen AX, treat as real progress.
                return controlsChanged || frozenAXStreak < config.frozenAXThreshold
            }
            return false
        }()

        if genuineProgress {
            noProgressStreak = 0
            if structuralProgress {
                consecutiveNovelStates += 1
            } else {
                consecutiveNovelStates = 0
            }
            if obs.nowMs > 0 { lastProgressMs = obs.nowMs }
            // Only clear prior strategy-switch strikes when genuine structural/semantic progress occurs,
            // never from pure pixel jitter (e.g., loading spinner/clock) on a frozen AX tree.
            if obs.milestoneAdvanced || (structuralProgress && consecutiveNovelStates >= 2) {
                strategySwitchCount = 0
                awaitingPostSwitchRecovery = false
                stepsSinceLastSwitch = 0
                recentFailedSummaries.removeAll(keepingCapacity: true)
            }
            return .healthy
        }

        consecutiveNovelStates = 0
        noProgressStreak += 1

        // Check wall-clock stagnation if timestamps are supplied.
        let wallClockStalled: Bool = {
            guard let limit = config.maxStalledDurationMs,
                  let lastMs = lastProgressMs,
                  obs.nowMs > 0 else { return false }
            return (obs.nowMs - lastMs) >= limit && noProgressStreak >= 3
        }()

        // Identify the specific stagnation reason, if any threshold is crossed.
        let activeThreshold = awaitingPostSwitchRecovery ? config.postSwitchGraceSteps : config.noProgressThreshold
        var triggerReason: String?
        if oscillationDetected {
            triggerReason = "界面在少数状态间来回打转（疑似循环切换），任务未实质推进"
        } else if consecutiveFailureStreak >= config.consecutiveFailureThreshold {
            triggerReason = "连续 \(consecutiveFailureStreak) 次操作/命令执行失败"
        } else if frozenAXStreak >= config.frozenAXThreshold {
            triggerReason = "窗口控件与状态连续多轮未发生实质变化（可能卡在加载、弹窗或无响应按钮）"
        } else if wallClockStalled {
            triggerReason = "长时间运行但未检测到有效阶段进展"
        } else if noProgressStreak >= activeThreshold {
            triggerReason = "连续多轮操作后未检测到有效进展"
        }

        guard let reason = triggerReason else {
            return .healthy
        }

        // Tier 1: Auto strategy pivot before giving up.
        if strategySwitchCount < config.maxStrategySwitches {
            strategySwitchCount += 1
            noProgressStreak = 0
            frozenAXStreak = 0
            consecutiveFailureStreak = 0
            awaitingPostSwitchRecovery = true
            stepsSinceLastSwitch = 0
            if obs.nowMs > 0 { lastProgressMs = obs.nowMs }
            // Keep only the last 2 states so the oscillation detector doesn't immediately re-fire on the very next step.
            if recentStates.count > 2 {
                recentStates = Array(recentStates.suffix(2))
            }
            let failedNote = recentFailedSummaries.isEmpty
                ? ""
                : "（近期无效尝试：\(recentFailedSummaries.suffix(2).joined(separator: "；"))）"
            let directive = "⚠️ 进展看门狗触发第 \(strategySwitchCount)/\(config.maxStrategySwitches) 次自动换策略：\(reason)\(failedNote)。请立刻放弃刚才的无效路径，改用完全不同的方法（例如：重新定位目标、使用当前设备允许的其他操作，或检查目标是否已达成直接 done）；若确认缺少人工信息或环境异常，请直接调用 fail 说明原因。"
            return .switchStrategy(directive: directive, reason: reason, attempt: strategySwitchCount)
        }

        // Tier 2: Exhausted strategy pivots -> suspend cleanly and call human.
        let summary = "已自动尝试切换 \(strategySwitchCount) 次策略，但任务仍无实质进展（\(reason)）。已暂停执行以节省 Token，请检查当前界面，人工处理后可点击「继续执行」或输入补充指令。"
        return .suspendForHuman(reason: reason, summary: summary)
    }

    /// Detects 2-state (A,B,A,B,A,B) or 3-state (A,B,C,A,B,C,A,B,C) oscillating cycles
    /// as well as bouncing within <= 2 states across the last 6 steps.
    private func detectOscillation() -> Bool {
        if recentStates.count >= 6 {
            let tail6 = Array(recentStates.suffix(6))
            let unique6 = Set(tail6)
            if unique6.count <= 2 {
                // Only flag as oscillation if it actually flipped back (not already handled as pure static wait).
                let transitions = zip(tail6, tail6.dropFirst()).filter { $0 != $1 }.count
                if transitions >= 3 {
                    return true
                }
            }
        }
        if recentStates.count >= 9 {
            let tail9 = Array(recentStates.suffix(9))
            let p1 = Array(tail9[0..<3])
            let p2 = Array(tail9[3..<6])
            let p3 = Array(tail9[6..<9])
            if p1 == p2 && p2 == p3 && Set(p1).count >= 2 {
                return true
            }
        }
        return false
    }
}
