import Foundation
import Testing
@testable import DiveCore

@Suite("PanelPlacement")
struct PanelPlacementTests {
    private let primary = ScreenVisibleArea(
        displayID: 1,
        frame: PanelRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: PanelRect(x: 0, y: 0, width: 1440, height: 875)
    )

    private let rightExternal = ScreenVisibleArea(
        displayID: 2,
        frame: PanelRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleFrame: PanelRect(x: 1440, y: 0, width: 1920, height: 1055)
    )

    private let topExternal = ScreenVisibleArea(
        displayID: 3,
        frame: PanelRect(x: 0, y: 900, width: 1440, height: 900),
        visibleFrame: PanelRect(x: 0, y: 900, width: 1440, height: 875)
    )

    @Test("Default frame lands top-center 12pt below menu bar")
    func defaultPlacement() {
        let expanded = PanelSize(width: 560, height: 336)
        let resolved = PanelPlacement.resolveFrame(
            size: expanded,
            anchor: nil,
            screens: [primary],
            preferredDisplayID: primary.displayID
        )
        #expect(resolved.resolvedDisplayID == 1)
        #expect(resolved.frame == PanelRect(x: 440, y: 527, width: 560, height: 336))
    }

    @Test("Expanded panel keeps top-center pinned across Settings and collapse/expand")
    func topCenterPinnedAcrossResizes() {
        let expandedSize = PanelSize(width: 560, height: 336)
        let dragged = PanelRect(x: 120, y: 420, width: 560, height: 336) // midX=400, maxY=756
        let anchor = PanelPlacement.makeAnchor(for: dragged, on: primary)

        // Open Settings (560x668): top edge stays pinned at maxY = 756.
        let settings = PanelPlacement.resolveFrame(
            size: PanelSize(width: 560, height: 668),
            anchor: anchor,
            screens: [primary]
        ).frame
        #expect(settings.x == 120)
        #expect(settings.maxY == 756)
        #expect(settings.y == 88)

        // Collapse to compact island (276x44): top-center stays right where the header was.
        let compact = PanelPlacement.resolveFrame(
            size: PanelSize(width: 276, height: 44),
            anchor: anchor,
            screens: [primary]
        ).frame
        #expect(compact.midX == 400)
        #expect(compact.maxY == 756)

        // Expand back to original size: returns to exact dragged coordinates.
        let restored = PanelPlacement.resolveFrame(
            size: expandedSize,
            anchor: anchor,
            screens: [primary]
        ).frame
        #expect(restored == dragged)
    }

    @Test("Compact island parked at bottom-right expands safely inside screen and collapses back to exact pixel")
    func bottomRightCompactExpandCollapseRoundTrip() {
        let compactDrop = PanelRect(x: 1150, y: 12, width: 276, height: 44)
        let anchor = PanelPlacement.makeAnchor(for: compactDrop, on: primary)

        // Expand to 560x336: clamped cleanly into bottom-right corner inside edgeMargin=6.
        let expanded = PanelPlacement.resolveFrame(
            size: PanelSize(width: 560, height: 336),
            anchor: anchor,
            screens: [primary]
        ).frame
        #expect(expanded.x == 1440 - 6 - 560)
        #expect(expanded.y == 6)
        #expect(expanded.maxX <= primary.visibleFrame.maxX - 6)
        #expect(expanded.minY >= primary.visibleFrame.minY + 6)

        // Collapse back without dragging: returns to exact original compactDrop position!
        let collapsed = PanelPlacement.resolveFrame(
            size: PanelSize(width: 276, height: 44),
            anchor: anchor,
            screens: [primary]
        ).frame
        #expect(collapsed == compactDrop)
    }

    @Test("Live drag clamps inside single screen without escaping menu bar or Dock")
    func liveDragSingleScreenClamp() {
        let proposedAboveMenu = PanelRect(x: -40, y: 920, width: 276, height: 44)
        let clamped = PanelPlacement.clampForLiveDrag(
            proposedFrame: proposedAboveMenu,
            screens: [primary],
            cursor: PanelPoint(x: 20, y: 890)
        )
        #expect(clamped.minX == 6)
        #expect(clamped.maxY == primary.visibleFrame.maxY - 6)
    }

    @Test("Live drag crosses side-by-side and stacked dual-display seams freely")
    func liveDragCrossesDualDisplaySeams() {
        // Side-by-side: dragging rightward from primary across x=1440 into rightExternal.
        let crossingRight = PanelRect(x: 1320, y: 600, width: 276, height: 44)
        let clampedRight = PanelPlacement.clampForLiveDrag(
            proposedFrame: crossingRight,
            screens: [primary, rightExternal],
            cursor: PanelPoint(x: 1410, y: 620)
        )
        #expect(clampedRight.x == 1320) // NOT stopped at primary.maxX - 276!
        #expect(clampedRight.y == 600)

        // Stacked: dragging upward from primary across y=900 into topExternal.
        let crossingUp = PanelRect(x: 500, y: 880, width: 276, height: 44)
        let clampedUp = PanelPlacement.clampForLiveDrag(
            proposedFrame: crossingUp,
            screens: [primary, topExternal],
            cursor: PanelPoint(x: 620, y: 895)
        )
        #expect(clampedUp.y == 880) // NOT stopped at primary.visibleFrame.maxY!
    }

    @Test("Settle after drag lands cleanly on majority monitor")
    func settleAfterDragOntoSecondMonitor() {
        let mostlyRight = PanelRect(x: 1390, y: 500, width: 276, height: 44) // 50pt on primary, 226pt on rightExternal
        let settled = PanelPlacement.settleAfterDrag(
            frame: mostlyRight,
            screens: [primary, rightExternal],
            cursor: PanelPoint(x: 1520, y: 520)
        )
        #expect(settled?.screen.displayID == rightExternal.displayID)
        #expect(settled?.frame.minX == rightExternal.visibleFrame.minX + 6)
    }

    @Test("Disconnected external display falls back proportionally onto remaining screen")
    func disconnectedMonitorFallback() {
        let onExternal = PanelRect(x: 1440 + 1600, y: 980, width: 276, height: 44) // near top-right of rightExternal
        let anchor = PanelPlacement.makeAnchor(for: onExternal, on: rightExternal)

        // External display unplugged: only primary remains.
        let resolved = PanelPlacement.resolveFrame(
            size: PanelSize(width: 276, height: 44),
            anchor: anchor,
            screens: [primary],
            fallbackDisplayID: primary.displayID
        )
        #expect(resolved.resolvedDisplayID == primary.displayID)
        #expect(resolved.frame.minX >= primary.visibleFrame.minX + 6)
        #expect(resolved.frame.maxX <= primary.visibleFrame.maxX - 6)
        #expect(resolved.frame.maxY <= primary.visibleFrame.maxY - 6)
        #expect(resolved.frame.midX > primary.visibleFrame.midX) // stays on the right half
    }

    @Test("Cross-display shortcut summon moves panel proportionally to cursor monitor")
    func crossDisplayShortcutSummon() {
        let onPrimaryLeft = PanelRect(x: 40, y: 500, width: 560, height: 336)
        let anchor = PanelPlacement.makeAnchor(for: onPrimaryLeft, on: primary)

        let summoned = PanelPlacement.resolveFrame(
            size: PanelSize(width: 560, height: 336),
            anchor: anchor,
            screens: [primary, rightExternal],
            preferredDisplayID: rightExternal.displayID
        )
        #expect(summoned.resolvedDisplayID == rightExternal.displayID)
        #expect(summoned.frame.minX >= rightExternal.visibleFrame.minX + 6)
        #expect(summoned.frame.midX < rightExternal.visibleFrame.midX) // preserved left-side preference
    }

    @Test("Oversized panel on short display keeps header reachable below menu bar")
    func smallScreenFallback() {
        let tiny = ScreenVisibleArea(
            displayID: 9,
            frame: PanelRect(x: 0, y: 0, width: 500, height: 600),
            visibleFrame: PanelRect(x: 0, y: 0, width: 500, height: 575)
        )
        let settings = PanelSize(width: 560, height: 668)
        let frame = PanelPlacement.defaultFrame(size: settings, on: tiny)
        #expect(frame.maxY == tiny.visibleFrame.maxY)
        #expect(frame.midX == tiny.visibleFrame.midX)
    }

    @Test("SavedPanelAnchor encodes and decodes cleanly via JSON")
    func anchorCodableRoundTrip() throws {
        let anchor = PanelPlacement.makeAnchor(
            for: PanelRect(x: 300, y: 500, width: 560, height: 336),
            on: primary
        )
        let data = try JSONEncoder().encode(anchor)
        let decoded = try JSONDecoder().decode(SavedPanelAnchor.self, from: data)
        #expect(decoded == anchor)
    }
}
