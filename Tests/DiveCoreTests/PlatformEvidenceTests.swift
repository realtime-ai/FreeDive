import Testing
import LiveHarness
import DiveCore

@Test func visualOnlySurfaceRequiresFreshPixelsEvenForIdenticalHash() {
    let decision = ScreenshotPolicy.evaluate(.init(
        stepIndex: 2, goal: "画图", mode: .act, appName: "Canvas", windowTitle: "Drawing",
        screenHash: 7, lastSentScreenshotHash: 7, hasControlEvidence: false))
    #expect(decision == .attachImage(reason: "visual_only"))
}

@Test func unknownFocusStopsChainedTyping() {
    let result = BurstBrakeGuard.evaluate(.init(
        action: .type(text: "sample", elementId: nil, x: nil, y: nil, submit: false),
        burstIndex: 1, expectedAppPID: 1, selfPID: 2, frontmostPID: 1,
        frontmostBundleID: nil, frontmostAppName: nil, expectedAppName: "Editor",
        windowTitle: "", liveFocusIsEditable: nil, newModalPopupAppeared: false))
    guard case .brake(.focusOrPriorFailure, _, _) = result else {
        Issue.record("Unknown focus must not authorize blind text entry")
        return
    }
}
