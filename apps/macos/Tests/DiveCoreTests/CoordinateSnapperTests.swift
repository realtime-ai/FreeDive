import LiveHarness
import Testing
@testable import DiveCore

struct CoordinateSnapperTests {
    private let elements: [WindowElement] = [
        WindowElement(id: 1, role: "AXTextArea", title: "What's happening?", x: 300, y: 120, width: 420, height: 140),
        WindowElement(id: 2, role: "AXButton", title: "Post", x: 640, y: 270, width: 64, height: 34),
        WindowElement(id: 3, role: "AXButton", title: "Reload", x: 60, y: 40, width: 28, height: 28),
        WindowElement(id: 4, role: "AXButton", title: "DisabledBtn", enabled: false, x: 800, y: 800, width: 50, height: 30)
    ]

    @Test func snapsNamedControlWithinRange() {
        // Model estimated (650, 298) with label "Post" -> slightly off center (672, 287), snaps to #2.
        let hit = CoordinateSnapper.snap(x: 650, y: 298, label: "Post", elements: elements)
        #expect(hit?.id == 2)
    }

    @Test func snapsUnlabeledNearSmallInteractiveButton() {
        // Model estimated (92, 54) without label, 4 normalized units right of Reload [60..88, 40..68] -> snaps to #3.
        let hit = CoordinateSnapper.snap(x: 92, y: 54, label: "", elements: elements)
        #expect(hit?.id == 3)
    }

    @Test func doesNotHijackBlankCanvasOrLargeContainers() {
        // Clicking open canvas far from controls stays untouched.
        #expect(CoordinateSnapper.snap(x: 500, y: 500, label: "空白处", elements: elements) == nil)
        // Generic label inside large AXTextArea does not snap blindly.
        #expect(CoordinateSnapper.snap(x: 400, y: 160, label: "页面内容区", elements: elements) == nil)
        // Disabled control is never snapped to.
        #expect(CoordinateSnapper.snap(x: 825, y: 815, label: "DisabledBtn", elements: elements) == nil)
    }

    @Test func neverHijacksFloatingContextMenuItemOntoUnrelatedUnderlyingButton() {
        // Reproduces #Daily:#30: right-click context menu item "撤回" floats over WeCom's
        // underlying toolbar button "快速会议". Because "撤回" is a specific label not in the
        // main window's AX tree, CoordinateSnapper MUST return nil rather than snapping to "快速会议".
        let wecomButtons = [
            WindowElement(id: 1, role: "AXButton", title: "快速会议", x: 930, y: 740, width: 42, height: 32)
        ]
        let hit = CoordinateSnapper.snap(x: 950, y: 755, label: "撤回", elements: wecomButtons)
        #expect(hit == nil)

        // When the model actually wants "快速会议", Stage 1 named snap still matches cleanly.
        let intentional = CoordinateSnapper.snap(x: 950, y: 755, label: "快速会议", elements: wecomButtons)
        #expect(intentional?.id == 1)
    }
}
