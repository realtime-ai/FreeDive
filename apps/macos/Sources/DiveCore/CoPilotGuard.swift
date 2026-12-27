import Foundation

/// Pure, deterministic state machine for OpenAI Skydive-style foreground human-AI co-piloting.
///
/// Option 1 policy:
/// - Double-Esc (30...650ms) ALWAYS hard-stops the task (both Act and Guide modes).
/// - Physical human mouse movement (>= 28pt), click, scroll, or non-Esc keyboard input while
///   acting triggers a polite **Yield + NACK**:
///   1) increments monotonic `yieldGeneration` (invalidating any in-flight LLM stream or queued burst),
///   2) signals immediate release of held synthetic mouse buttons / modifiers,
///   3) pauses AI execution until the human is idle for the settle window, then resumes on a fresh frame.
public enum HumanInputEvent: Equatable, Sendable {
    case mouseMoved(x: Double, y: Double)
    case mouseClick
    case scrollWheel
    case keyDown(isEscape: Bool)
}

public enum CoPilotDirective: Equatable, Sendable {
    case ignore
    case yield(reason: String, generation: UInt64, settleDelayMs: Double, isNewYield: Bool)
    case hardStop(reason: String)
}

public struct CoPilotStateMachine: Sendable {
    public var active: Bool = false
    public var guideMode: Bool = false
    public var isYielding: Bool = false
    public private(set) var yieldGeneration: UInt64 = 0
    public private(set) var lastYieldReason: String?
    public var syntheticUntilMs: Double = 0
    public var expectedCursor: (x: Double, y: Double)?
    public var lastEscMs: Double = 0
    public var settleDeadlineMs: Double = 0

    public var mouseMoveThresholdPt: Double
    public var suppressedMouseOverridePt: Double
    public var mouseSettleDelayMs: Double
    public var inputSettleDelayMs: Double
    public var doubleEscMinMs: Double
    public var doubleEscMaxMs: Double

    public init(
        mouseMoveThresholdPt: Double = 28,
        suppressedMouseOverridePt: Double = 48,
        mouseSettleDelayMs: Double = 1000,
        inputSettleDelayMs: Double = 1250,
        doubleEscMinMs: Double = 30,
        doubleEscMaxMs: Double = 650
    ) {
        self.mouseMoveThresholdPt = mouseMoveThresholdPt
        self.suppressedMouseOverridePt = suppressedMouseOverridePt
        self.mouseSettleDelayMs = mouseSettleDelayMs
        self.inputSettleDelayMs = inputSettleDelayMs
        self.doubleEscMinMs = doubleEscMinMs
        self.doubleEscMaxMs = doubleEscMaxMs
    }

    public mutating func start(
        guideMode: Bool,
        nowMs: Double,
        graceMs: Double = 450,
        initialCursor: (x: Double, y: Double)? = nil
    ) {
        self.active = true
        self.guideMode = guideMode
        self.isYielding = false
        self.lastYieldReason = nil
        self.lastEscMs = 0
        self.settleDeadlineMs = 0
        self.syntheticUntilMs = nowMs + graceMs
        self.expectedCursor = initialCursor
    }

    public mutating func stop() {
        self.active = false
        self.isYielding = false
        self.settleDeadlineMs = 0
    }

    public mutating func suppressForSyntheticAction(
        nowMs: Double,
        durationMs: Double = 180,
        expectedPoint: (x: Double, y: Double)? = nil
    ) {
        syntheticUntilMs = max(syntheticUntilMs, nowMs + durationMs)
        if let expectedPoint {
            expectedCursor = expectedPoint
        }
    }

    /// Evaluates an untagged (non-synthetic) physical human input event.
    /// When `usesEventTap == true`, synthetic CGEvents were already filtered by `SkyDiveSyntheticEventTag`,
    /// so genuine clicks/keys/scrolls and large hand grabs are NEVER masked by `syntheticUntilMs`.
    public mutating func handleHumanEvent(
        _ event: HumanInputEvent,
        nowMs: Double,
        inPanel: Bool = false,
        usesEventTap: Bool = true
    ) -> CoPilotDirective {
        guard active else { return .ignore }

        // Double-Esc ALWAYS hard-stops in both Act and Guide modes, even during suppression or yield.
        if case .keyDown(let isEscape) = event, isEscape {
            let delta = nowMs - lastEscMs
            lastEscMs = nowMs
            if delta >= doubleEscMinMs && delta <= doubleEscMaxMs {
                active = false
                isYielding = false
                return .hardStop(reason: "连按两次 Esc，已立即停止")
            }
            return .ignore
        }

        // In Guide mode the user freely moves/clicks/types; only double-Esc stops.
        guard !guideMode else { return .ignore }
        if inPanel { return .ignore }

        let suppressed = nowMs < syntheticUntilMs

        switch event {
        case .mouseMoved(let x, let y):
            if let base = expectedCursor {
                let dist = hypot(x - base.x, y - base.y)
                if isYielding {
                    // Any continued hand motion (>= 4pt) keeps extending the settle timer.
                    guard dist >= 4 else { return .ignore }
                    expectedCursor = (x, y)
                    return enterOrExtendYield(reason: "鼠标移动", nowMs: nowMs, delayMs: mouseSettleDelayMs)
                }
                let threshold = suppressed
                    ? (usesEventTap ? suppressedMouseOverridePt : Double.infinity)
                    : mouseMoveThresholdPt
                guard dist >= threshold else { return .ignore }
                expectedCursor = (x, y)
                return enterOrExtendYield(reason: "鼠标移动", nowMs: nowMs, delayMs: mouseSettleDelayMs)
            } else {
                expectedCursor = (x, y)
                return .ignore
            }

        case .mouseClick:
            // Fallback NSEvent monitor cannot distinguish synthetic tags, so honor suppression there.
            if suppressed && !usesEventTap { return .ignore }
            return enterOrExtendYield(reason: "鼠标点击", nowMs: nowMs, delayMs: inputSettleDelayMs)

        case .scrollWheel:
            if suppressed && !usesEventTap { return .ignore }
            return enterOrExtendYield(reason: "滚轮滚动", nowMs: nowMs, delayMs: inputSettleDelayMs)

        case .keyDown(isEscape: false):
            if suppressed && !usesEventTap { return .ignore }
            return enterOrExtendYield(reason: "键盘输入", nowMs: nowMs, delayMs: inputSettleDelayMs)

        case .keyDown(isEscape: true):
            return .ignore
        }
    }

    /// Marks the human idle period complete when `nowMs >= settleDeadlineMs`.
    /// Returns the settled `yieldGeneration` if a transition from yielding -> resumed occurred.
    public mutating func settleIfReady(
        nowMs: Double,
        currentCursor: (x: Double, y: Double)? = nil
    ) -> UInt64? {
        guard active, isYielding, nowMs >= settleDeadlineMs else { return nil }
        isYielding = false
        if let currentCursor {
            expectedCursor = currentCursor
        }
        return yieldGeneration
    }

    private mutating func enterOrExtendYield(
        reason: String,
        nowMs: Double,
        delayMs: Double
    ) -> CoPilotDirective {
        let wasYielding = isYielding
        isYielding = true
        yieldGeneration &+= 1
        lastYieldReason = reason
        settleDeadlineMs = nowMs + delayMs
        return .yield(
            reason: reason,
            generation: yieldGeneration,
            settleDelayMs: delayMs,
            isNewYield: !wasYielding
        )
    }
}

/// Tracks currently pressed synthetic mouse buttons and modifier masks so any human yield or
/// hard stop can immediately post matching release events without leaving stuck drags or keys.
public enum HeldMouseButton: Hashable, Sendable {
    case left
    case right
    case center
}

public struct SyntheticReleasePlan: Equatable, Sendable {
    public let buttonsToRelease: [HeldMouseButton]
    public let releasePoint: (x: Double, y: Double)
    public let shouldClearModifiers: Bool

    public var isEmpty: Bool {
        buttonsToRelease.isEmpty && !shouldClearModifiers
    }

    public static func == (lhs: SyntheticReleasePlan, rhs: SyntheticReleasePlan) -> Bool {
        lhs.buttonsToRelease == rhs.buttonsToRelease
            && lhs.releasePoint.x == rhs.releasePoint.x
            && lhs.releasePoint.y == rhs.releasePoint.y
            && lhs.shouldClearModifiers == rhs.shouldClearModifiers
    }
}

public struct SyntheticInputHoldState: Sendable {
    private var heldButtons: [HeldMouseButton] = []
    private var lastPoint: (x: Double, y: Double) = (0, 0)
    private var heldModifierMask: UInt64 = 0

    public init() {}

    public var hasHeldInputs: Bool {
        !heldButtons.isEmpty || heldModifierMask != 0
    }

    public mutating func beginMouseDown(_ button: HeldMouseButton, x: Double, y: Double, modifierMask: UInt64 = 0) {
        if !heldButtons.contains(button) {
            heldButtons.append(button)
        }
        lastPoint = (x, y)
        heldModifierMask |= modifierMask
    }

    public mutating func updateDragPoint(x: Double, y: Double) {
        lastPoint = (x, y)
    }

    public mutating func endMouseUp(_ button: HeldMouseButton, x: Double, y: Double) {
        heldButtons.removeAll { $0 == button }
        lastPoint = (x, y)
        if heldButtons.isEmpty {
            heldModifierMask = 0
        }
    }

    public mutating func beginKeyDown(modifierMask: UInt64) {
        heldModifierMask |= modifierMask
    }

    public mutating func endKeyUp() {
        if heldButtons.isEmpty {
            heldModifierMask = 0
        }
    }

    /// Atomically drains all currently held synthetic buttons and modifier flags into a release plan.
    public mutating func drainReleasePlan() -> SyntheticReleasePlan {
        let plan = SyntheticReleasePlan(
            buttonsToRelease: heldButtons,
            releasePoint: lastPoint,
            shouldClearModifiers: heldModifierMask != 0
        )
        heldButtons.removeAll()
        heldModifierMask = 0
        return plan
    }
}

/// Evaluates whether an unexpected background process or system security prompt stole foreground
/// focus before a GUI action lands (inspired by OpenAI Skydive's `SystemFocusStealPreventer`).
public enum FocusStealVerdict: Equatable, Sendable {
    case ok
    case permissionDialog(bundleID: String)
    case focusStolen(actualAppName: String)
}

public enum FocusStealGuard {
    public static let permissionDialogBundles: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.SecurityAgent"
    ]

    public static func evaluate(
        expectedPID: Int32,
        selfPID: Int32,
        frontmostPID: Int32,
        frontmostBundleID: String?,
        frontmostAppName: String?,
        isChainedStep: Bool,
        allowsAppSwitch: Bool
    ) -> FocusStealVerdict {
        if allowsAppSwitch { return .ok }
        if let bid = frontmostBundleID, permissionDialogBundles.contains(bid) {
            // If the target itself IS the permission dialog (e.g., clicking Allow), allow it.
            if expectedPID == frontmostPID { return .ok }
            return .permissionDialog(bundleID: bid)
        }
        if isChainedStep,
           expectedPID > 0,
           frontmostPID > 0,
           frontmostPID != expectedPID,
           frontmostPID != selfPID {
            return .focusStolen(actualAppName: frontmostAppName ?? "其他应用")
        }
        return .ok
    }
}
