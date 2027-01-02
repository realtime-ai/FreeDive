import Foundation
import Testing
@testable import DiveCore

@Suite("NotchDock")
struct NotchDockTests {
    private let notchedMacBook = ScreenVisibleArea(
        displayID: 1,
        frame: PanelRect(x: 0, y: 0, width: 1728, height: 1117),
        visibleFrame: PanelRect(x: 0, y: 0, width: 1728, height: 1085),
        notchRect: PanelRect(x: 771.5, y: 1085, width: 185, height: 32)
    )

    private let externalNoNotch = ScreenVisibleArea(
        displayID: 2,
        frame: PanelRect(x: 1728, y: 0, width: 1920, height: 1080),
        visibleFrame: PanelRect(x: 1728, y: 0, width: 1920, height: 1055)
    )

    private let autoHideMenuDisplay = ScreenVisibleArea(
        displayID: 3,
        frame: PanelRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: PanelRect(x: 0, y: 0, width: 1440, height: 900)
    )

    private let stackedTopExternal = ScreenVisibleArea(
        displayID: 4,
        frame: PanelRect(x: 0, y: 1117, width: 1728, height: 1080),
        visibleFrame: PanelRect(x: 0, y: 1117, width: 1728, height: 1055)
    )

    @Test("Island rect honors real MacBook hardware notch and synthesizes top-center zone on non-notch displays")
    func islandRectGeometry() {
        #expect(NotchDockPolicy.islandRect(for: notchedMacBook) == PanelRect(x: 771.5, y: 1085, width: 185, height: 32))
        #expect(NotchDockPolicy.effectiveTopEdge(for: notchedMacBook) == 1085)

        let extIsland = NotchDockPolicy.islandRect(for: externalNoNotch)
        #expect(extIsland.midX == externalNoNotch.frame.midX)
        #expect(extIsland.maxY == externalNoNotch.frame.maxY)
        #expect(extIsland.height == 25)
        #expect(extIsland.width == NotchDockPolicy.defaultVirtualIslandWidth)

        let autoHideIsland = NotchDockPolicy.islandRect(for: autoHideMenuDisplay)
        #expect(autoHideIsland.midX == autoHideMenuDisplay.frame.midX)
        #expect(autoHideIsland.height == NotchDockPolicy.defaultVirtualIslandHeight)
        #expect(NotchDockPolicy.effectiveTopEdge(for: autoHideMenuDisplay) == 900 - NotchDockPolicy.defaultVirtualIslandHeight)
    }

    @Test("Default placement and normal top-edge drags never accidentally trigger notch drop")
    func defaultAndCornerDragsDoNotTriggerDrop() {
        let defaultExpanded = PanelPlacement.defaultFrame(
            size: PanelSize(width: 560, height: 336),
            on: notchedMacBook
        )
        // Grabbing header 32pt below top at default topInset=12.
        let defaultCursor = PanelPoint(x: defaultExpanded.midX, y: defaultExpanded.maxY - 32)
        #expect(NotchDockPolicy.dropTargetScreen(
            proposedFrame: defaultExpanded,
            cursor: defaultCursor,
            in: [notchedMacBook]
        ) == nil)

        // Grabbing top grab bar 8pt below top at default topInset=12 (cursor.y = 1065 < 1085 - 12 = 1073).
        let grabBarCursor = PanelPoint(x: defaultExpanded.midX, y: defaultExpanded.maxY - 8)
        #expect(NotchDockPolicy.dropTargetScreen(
            proposedFrame: defaultExpanded,
            cursor: grabBarCursor,
            in: [notchedMacBook]
        ) == nil)

        // Dragging into top-left or top-right corner should NOT trigger notch auto-hide.
        let topLeftFrame = PanelRect(x: 20, y: 1085 - 336 + 10, width: 560, height: 336)
        #expect(NotchDockPolicy.dropTargetScreen(
            proposedFrame: topLeftFrame,
            cursor: PanelPoint(x: 160, y: 1100),
            in: [notchedMacBook]
        ) == nil)

        let topRightFrame = PanelRect(x: 1140, y: 1085 - 336 + 10, width: 560, height: 336)
        #expect(NotchDockPolicy.dropTargetScreen(
            proposedFrame: topRightFrame,
            cursor: PanelPoint(x: 1500, y: 1100),
            in: [notchedMacBook]
        ) == nil)
    }

    @Test("Pushing cursor or panel top into the notch triggers drop target")
    func pushingIntoNotchTriggersDrop() {
        // Case A: cursor pushed right into the notch strip.
        let panelBelowNotch = PanelRect(x: 584, y: 1085 - 336, width: 560, height: 336)
        let cursorInNotch = PanelPoint(x: 864, y: 1096)
        let hitA = NotchDockPolicy.dropTargetScreen(
            proposedFrame: panelBelowNotch,
            cursor: cursorInNotch,
            in: [notchedMacBook]
        )
        #expect(hitA?.displayID == notchedMacBook.displayID)

        // Case B: user grabbed lower on header (cursor.y = 1060) and pushed proposed top edge 10pt into notch.
        let pushedPanel = PanelRect(x: 584, y: 1095 - 336, width: 560, height: 336)
        let lowerHeaderCursor = PanelPoint(x: 864, y: 1060)
        let hitB = NotchDockPolicy.dropTargetScreen(
            proposedFrame: pushedPanel,
            cursor: lowerHeaderCursor,
            in: [notchedMacBook]
        )
        #expect(hitB?.displayID == notchedMacBook.displayID)
    }

    @Test("Stacked upper monitor disables notch drop on lower monitor's shared seam")
    func stackedMonitorsDoNotTrapUpwardDrag() {
        let pushedUp = PanelRect(x: 584, y: 1100 - 336, width: 560, height: 336)
        let cursorAtSeam = PanelPoint(x: 864, y: 1105)
        let hit = NotchDockPolicy.dropTargetScreen(
            proposedFrame: pushedUp,
            cursor: cursorAtSeam,
            in: [notchedMacBook, stackedTopExternal]
        )
        #expect(hit == nil)
    }

    @Test("Post-dock exit gate prevents immediate bounce-back until cursor leaves notch area")
    func postDockExitGateAndDwellReveal() {
        var machine = NotchHoverMachine()
        let screens = [notchedMacBook]
        let panelSize = PanelSize(width: 286, height: 44)
        let hiddenFrame = NotchDockPolicy.hiddenTuckFrame(size: panelSize, on: notchedMacBook)
        let notchCenter = PanelPoint(x: 864, y: 1098)

        // Drop into notch while cursor is still inside the notch.
        machine.dockAndHide(on: notchedMacBook, cursor: notchCenter)
        #expect(machine.mode == .dockedHidden(displayID: 1))
        #expect(machine.requiresCursorExitBeforeReveal)

        // Staying inside the notch right after dropping must NOT immediately reveal.
        #expect(machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 10.0, keepOpen: false) == .none)
        #expect(machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 10.5, keepOpen: false) == .none)
        #expect(machine.mode.isHidden)

        // Moving cursor down below hysteresis band clears exit gate.
        let away = PanelPoint(x: 864, y: 900)
        #expect(machine.tick(cursor: away, panelFrame: hiddenFrame, screens: screens, now: 11.0, keepOpen: false) == .none)
        #expect(!machine.requiresCursorExitBeforeReveal)

        // Quick swipe across notch (< dwell) does not reveal.
        let firstHit = machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 12.0, keepOpen: false)
        #expect(firstHit == .scheduleRevealCheck(afterSeconds: NotchDockPolicy.revealDwellSeconds))
        #expect(machine.isHoveringRevealTrigger)
        #expect(machine.tick(cursor: away, panelFrame: hiddenFrame, screens: screens, now: 12.05, keepOpen: false) == .none)
        #expect(!machine.isHoveringRevealTrigger)
        #expect(machine.mode.isHidden)

        // Next visit to notch + dwell >= 100ms reveals cleanly.
        _ = machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 13.0, keepOpen: false)
        let revealed = machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 13.12, keepOpen: false)
        #expect(revealed == .reveal(displayID: 1))
        #expect(machine.mode == .dockedRevealed(displayID: 1))
    }

    @Test("Revealed panel stays open across notch-to-panel corridor and while keepOpen is active, then auto-hides after grace")
    func revealedCorridorKeepOpenAndGraceHide() {
        var machine = NotchHoverMachine()
        let screens = [notchedMacBook]
        let panelFrame = NotchDockPolicy.revealedFrame(
            size: PanelSize(width: 560, height: 336),
            on: notchedMacBook
        )
        machine.dockRevealed(on: notchedMacBook)

        // Moving straight down across the 6pt gap between notch and panel keeps it open.
        let inGap = PanelPoint(x: 864, y: 1082)
        #expect(machine.tick(cursor: inGap, panelFrame: panelFrame, screens: screens, now: 20.0, keepOpen: false) == .none)

        // Resting inside the revealed panel keeps it open.
        let inPanel = PanelPoint(x: panelFrame.midX, y: panelFrame.midY)
        #expect(machine.tick(cursor: inPanel, panelFrame: panelFrame, screens: screens, now: 20.5, keepOpen: false) == .none)

        // Leaving corridor while typing / Settings open (`keepOpen == true`) does NOT start hide.
        let farAway = PanelPoint(x: 200, y: 200)
        #expect(machine.tick(cursor: farAway, panelFrame: panelFrame, screens: screens, now: 21.0, keepOpen: true) == .none)
        #expect(machine.tick(cursor: farAway, panelFrame: panelFrame, screens: screens, now: 25.0, keepOpen: true) == .none)
        #expect(machine.mode.isRevealed)

        // Once user finishes interacting (`keepOpen == false`), grace timer starts.
        let grace = machine.tick(cursor: farAway, panelFrame: panelFrame, screens: screens, now: 26.0, keepOpen: false)
        #expect(grace == .scheduleHideCheck(afterSeconds: NotchDockPolicy.hideGraceSeconds))

        // Returning to corridor before grace elapses cancels the hide!
        #expect(machine.tick(cursor: inPanel, panelFrame: panelFrame, screens: screens, now: 26.30, keepOpen: false) == .none)
        #expect(machine.hideStartedAt == nil)

        // Leaving again and staying away past grace triggers auto-hide.
        _ = machine.tick(cursor: farAway, panelFrame: panelFrame, screens: screens, now: 27.0, keepOpen: false)
        let hid = machine.tick(cursor: farAway, panelFrame: panelFrame, screens: screens, now: 27.50, keepOpen: false)
        #expect(hid == .hide(displayID: 1))
        #expect(machine.mode == .dockedHidden(displayID: 1))
        #expect(!machine.requiresCursorExitBeforeReveal) // cursor was already far away
    }

    @Test("Synthetic AI cursor movement into notch never triggers false reveal")
    func syntheticCursorIgnored() {
        var machine = NotchHoverMachine()
        let screens = [notchedMacBook]
        let hiddenFrame = NotchDockPolicy.hiddenTuckFrame(
            size: PanelSize(width: 286, height: 44),
            on: notchedMacBook
        )
        let notchCenter = PanelPoint(x: 864, y: 1098)

        machine.dockAndHide(on: notchedMacBook, cursor: PanelPoint(x: 400, y: 400))
        #expect(!machine.requiresCursorExitBeforeReveal)

        // AI moves mouse up to click a browser tab near the notch while suppressed.
        #expect(machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 1.0, keepOpen: false, isSyntheticCursor: true) == .none)
        #expect(machine.tick(cursor: notchCenter, panelFrame: hiddenFrame, screens: screens, now: 2.0, keepOpen: false, isSyntheticCursor: true) == .none)
        #expect(machine.mode.isHidden)
    }

    @Test("Disconnected docked external monitor falls back cleanly to remaining display and config encodes cleanly")
    func disconnectedMonitorFallbackAndCodable() throws {
        var machine = NotchHoverMachine()
        machine.dockAndHide(on: externalNoNotch, cursor: PanelPoint(x: 1900, y: 400))
        #expect(machine.mode == .dockedHidden(displayID: 2))

        // External display unplugged -> only notchedMacBook remains.
        let hiddenFrame = NotchDockPolicy.hiddenTuckFrame(
            size: PanelSize(width: 286, height: 44),
            on: notchedMacBook
        )
        let macNotch = PanelPoint(x: 864, y: 1098)
        _ = machine.tick(cursor: macNotch, panelFrame: hiddenFrame, screens: [notchedMacBook], now: 5.0, keepOpen: false)
        let reveal = machine.tick(cursor: macNotch, panelFrame: hiddenFrame, screens: [notchedMacBook], now: 5.15, keepOpen: false)
        #expect(reveal == .reveal(displayID: 1))
        #expect(machine.mode == .dockedRevealed(displayID: 1))

        let cfg = NotchDockConfig(displayID: 2)
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(NotchDockConfig.self, from: encoded)
        #expect(decoded == cfg)
    }
}
