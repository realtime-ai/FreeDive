import Testing
@testable import DiveCore

@Suite("CoPilotGuard (OpenAI Skydive Co-Pilot)")
struct CoPilotGuardTests {

    @Test("Option 1 yields politely on mouse move, click, scroll, and non-Esc key, incrementing NACK generation")
    func politeYieldIncrementsGeneration() {
        var sm = CoPilotStateMachine()
        sm.start(guideMode: false, nowMs: 1000, graceMs: 400, initialCursor: (100, 100))

        // Small jitter (< 28pt) is ignored after grace.
        let jitter = sm.handleHumanEvent(.mouseMoved(x: 112, y: 105), nowMs: 1600)
        #expect(jitter == .ignore)
        #expect(!sm.isYielding)
        #expect(sm.yieldGeneration == 0)

        // Genuine mouse move (>= 28pt) enters yield and increments generation.
        let move = sm.handleHumanEvent(.mouseMoved(x: 150, y: 100), nowMs: 1700)
        #expect(move == .yield(reason: "鼠标移动", generation: 1, settleDelayMs: 1000, isNewYield: true))
        #expect(sm.isYielding)
        #expect(sm.yieldGeneration == 1)

        // Subsequent click while yielding extends settle deadline without firing isNewYield again.
        let click = sm.handleHumanEvent(.mouseClick, nowMs: 2100)
        #expect(click == .yield(reason: "鼠标点击", generation: 2, settleDelayMs: 1250, isNewYield: false))
        #expect(sm.settleDeadlineMs == 3350)

        // Keyboard input extends again.
        let key = sm.handleHumanEvent(.keyDown(isEscape: false), nowMs: 2600)
        #expect(key == .yield(reason: "键盘输入", generation: 3, settleDelayMs: 1250, isNewYield: false))

        // Too early to settle.
        #expect(sm.settleIfReady(nowMs: 3500) == nil)
        #expect(sm.isYielding)

        // Settles once quiet past deadline.
        let resumedGen = sm.settleIfReady(nowMs: 3900, currentCursor: (300, 300))
        #expect(resumedGen == 3)
        #expect(!sm.isYielding)
        #expect(sm.expectedCursor?.x == 300)
    }

    @Test("Double-Esc always hard-stops even during synthetic suppression, yield, or Guide mode")
    func doubleEscHardStopsEverywhere() {
        var sm = CoPilotStateMachine()
        sm.start(guideMode: false, nowMs: 1000, graceMs: 500, initialCursor: (0, 0))
        // Trigger yield first
        _ = sm.handleHumanEvent(.mouseClick, nowMs: 1100, usesEventTap: true)
        #expect(sm.isYielding)

        // First Esc does not stop yet
        let first = sm.handleHumanEvent(.keyDown(isEscape: true), nowMs: 1200)
        #expect(first == .ignore)

        // Second Esc within 650ms hard-stops immediately
        let second = sm.handleHumanEvent(.keyDown(isEscape: true), nowMs: 1450)
        #expect(second == .hardStop(reason: "连按两次 Esc，已立即停止"))
        #expect(!sm.active)
        #expect(!sm.isYielding)

        // Guide mode ignores clicks/typing but still honors double-Esc
        sm.start(guideMode: true, nowMs: 5000, graceMs: 0, initialCursor: (0, 0))
        #expect(sm.handleHumanEvent(.mouseClick, nowMs: 5100) == .ignore)
        #expect(sm.handleHumanEvent(.keyDown(isEscape: false), nowMs: 5150) == .ignore)
        #expect(sm.handleHumanEvent(.keyDown(isEscape: true), nowMs: 5200) == .ignore)
        #expect(sm.handleHumanEvent(.keyDown(isEscape: true), nowMs: 5400) == .hardStop(reason: "连按两次 Esc，已立即停止"))
    }

    @Test("EventTap path still catches physical click or large hand grab during synthetic drag suppression")
    func eventTapCatchesHandGrabDuringSyntheticDrag() {
        var sm = CoPilotStateMachine()
        sm.start(guideMode: false, nowMs: 1000, graceMs: 0, initialCursor: (200, 200))
        sm.suppressForSyntheticAction(nowMs: 1010, durationMs: 260, expectedPoint: (205, 200))

        // Small residual warp movement near expected point is ignored during suppression.
        #expect(sm.handleHumanEvent(.mouseMoved(x: 215, y: 205), nowMs: 1050, usesEventTap: true) == .ignore)

        // Large untagged hand grab (>= 48pt away) breaks through immediately!
        let grab = sm.handleHumanEvent(.mouseMoved(x: 320, y: 200), nowMs: 1060, usesEventTap: true)
        #expect(grab == .yield(reason: "鼠标移动", generation: 1, settleDelayMs: 1000, isNewYield: true))

        // Physical click inside panel is ignored so user can tap Stop/Pause controls cleanly.
        sm.start(guideMode: false, nowMs: 2000, graceMs: 0, initialCursor: (200, 200))
        #expect(sm.handleHumanEvent(.mouseClick, nowMs: 2100, inPanel: true, usesEventTap: true) == .ignore)
    }

    @Test("SyntheticInputHoldState tracks held drag and modifiers and drains exact release plan")
    func syntheticHoldReleasePlan() {
        var hold = SyntheticInputHoldState()
        #expect(!hold.hasHeldInputs)

        hold.beginMouseDown(.left, x: 100, y: 120, modifierMask: 0x100000)
        hold.updateDragPoint(x: 260, y: 310)
        #expect(hold.hasHeldInputs)

        let plan = hold.drainReleasePlan()
        #expect(!plan.isEmpty)
        #expect(plan.buttonsToRelease == [.left])
        #expect(plan.releasePoint.x == 260 && plan.releasePoint.y == 310)
        #expect(plan.shouldClearModifiers)

        // Second drain is empty (idempotent)
        #expect(hold.drainReleasePlan().isEmpty)
        #expect(!hold.hasHeldInputs)
    }

    @Test("FocusStealGuard flags permission dialogs and unexpected mid-burst app switches")
    func focusStealDetection() {
        // Permission dialog popped up while targeting Reminders -> halt and re-observe
        let perm = FocusStealGuard.evaluate(
            expectedPID: 400,
            selfPID: 100,
            frontmostPID: 555,
            frontmostBundleID: "com.apple.UserNotificationCenter",
            frontmostAppName: "UserNotificationCenter",
            isChainedStep: false,
            allowsAppSwitch: false
        )
        #expect(perm == .permissionDialog(bundleID: "com.apple.UserNotificationCenter"))

        // Clicking Allow ON the permission dialog itself is allowed
        let permSelf = FocusStealGuard.evaluate(
            expectedPID: 555,
            selfPID: 100,
            frontmostPID: 555,
            frontmostBundleID: "com.apple.UserNotificationCenter",
            frontmostAppName: "UserNotificationCenter",
            isChainedStep: false,
            allowsAppSwitch: false
        )
        #expect(permSelf == .ok)

        // Unexpected WeChat popup stole focus on line 2 of a burst -> abort burst
        let stolen = FocusStealGuard.evaluate(
            expectedPID: 400,
            selfPID: 100,
            frontmostPID: 999,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "WeChat",
            isChainedStep: true,
            allowsAppSwitch: false
        )
        #expect(stolen == .focusStolen(actualAppName: "WeChat"))

        // Explicit open_app / goto / shell is never blocked
        let openApp = FocusStealGuard.evaluate(
            expectedPID: 400,
            selfPID: 100,
            frontmostPID: 999,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "WeChat",
            isChainedStep: true,
            allowsAppSwitch: true
        )
        #expect(openApp == .ok)
    }
}
