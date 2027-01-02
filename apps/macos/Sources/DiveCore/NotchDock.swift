import Foundation

/// Persisted notch auto-hide configuration (remembers which display the floating panel is docked to).
public struct NotchDockConfig: Codable, Equatable, Sendable {
    public var displayID: UInt32

    public init(displayID: UInt32) {
        self.displayID = displayID
    }
}

/// High-level dock state for the floating panel's Dynamic Island / Notch auto-hide interaction.
public enum NotchDockMode: Equatable, Sendable {
    /// Normal free-floating mode (never auto-hides).
    case floating
    /// Tucked into the top-center notch / Dynamic Island area; reveals on next mouse hover.
    case dockedHidden(displayID: UInt32)
    /// Temporarily revealed below the notch; re-hides automatically once pointer leaves and interaction ends.
    case dockedRevealed(displayID: UInt32)

    public var isDocked: Bool {
        switch self {
        case .floating: return false
        case .dockedHidden, .dockedRevealed: return true
        }
    }

    public var isHidden: Bool {
        if case .dockedHidden = self { return true }
        return false
    }

    public var isRevealed: Bool {
        if case .dockedRevealed = self { return true }
        return false
    }

    public var displayID: UInt32? {
        switch self {
        case .floating: return nil
        case .dockedHidden(let id), .dockedRevealed(let id): return id
        }
    }
}

/// Pure geometric rules for dragging the floating panel into the Mac notch / top-center Dynamic Island
/// to auto-hide, and hovering back near the notch to smoothly summon it again.
public enum NotchDockPolicy {
    /// Virtual island width used on displays without a physical camera notch.
    public static let defaultVirtualIslandWidth: Double = 188
    /// Virtual island height when the menu bar is auto-hidden on a non-notch display.
    public static let defaultVirtualIslandHeight: Double = 28

    /// Horizontal capture margin around the notch when dragging to dock.
    public static let dropHorizontalPadding: Double = 64
    /// Cursor distance below the notch/menu-bar edge that activates drop-to-hide during a drag.
    public static let dropCursorBelowEdge: Double = 12
    /// Upward push past the notch/menu-bar edge that activates drop-to-hide even when grabbing lower on the header.
    public static let dropPanelPushPastEdge: Double = 6

    /// Horizontal capture margin around the notch when hovering to reveal.
    public static let revealHorizontalPadding: Double = 44
    /// Vertical capture lip below the notch edge when hovering to reveal.
    public static let revealBelowEdge: Double = 14

    /// Larger hysteresis box the pointer must leave right after docking before hover-reveal arms again.
    public static let rearmExitHorizontalPadding: Double = 84
    public static let rearmExitBelowEdge: Double = 48

    /// Padding around the revealed panel that keeps it open while moving the mouse near or across it.
    public static let keepVisiblePadding: Double = 24
    /// Gap below the notch/menu-bar edge when the panel slides out on hover.
    public static let revealedTopInset: Double = 6

    /// Brief hover dwell before revealing (prevents flicker during fast pointer sweeps across the top edge).
    public static let revealDwellSeconds: Double = 0.10
    /// Grace delay after cursor leaves the safe corridor before sliding back into the notch.
    public static let hideGraceSeconds: Double = 0.45

    /// Returns the physical camera notch rect if present, or a virtual top-center Dynamic Island zone
    /// on external / non-notch displays.
    public static func islandRect(for screen: ScreenVisibleArea) -> PanelRect {
        if let notch = screen.notchRect, notch.width > 20, notch.height > 0 {
            return notch
        }
        let barDelta = screen.frame.maxY - screen.visibleFrame.maxY
        let height = barDelta >= 16 ? min(barDelta, 44) : defaultVirtualIslandHeight
        let width = min(defaultVirtualIslandWidth, max(120, screen.frame.width * 0.16))
        return PanelRect(
            x: screen.frame.midX - width / 2,
            y: screen.frame.maxY - height,
            width: width,
            height: height
        )
    }

    /// Bottom edge of the notch / menu-bar strip on `screen` in AppKit coordinates.
    public static func effectiveTopEdge(for screen: ScreenVisibleArea) -> Double {
        min(screen.visibleFrame.maxY, islandRect(for: screen).minY)
    }

    /// True when another monitor sits directly above `screen`'s notch area, so upward drags across
    /// stacked monitors should cross freely instead of docking.
    public static func hasTopNeighborAboveIsland(
        on screen: ScreenVisibleArea,
        in screens: [ScreenVisibleArea]
    ) -> Bool {
        let island = islandRect(for: screen)
        let seamTolerance: Double = 4
        return screens.contains { other in
            other.displayID != screen.displayID
                && other.frame.minY >= screen.frame.maxY - seamTolerance
                && other.frame.minX < island.maxX
                && other.frame.maxX > island.minX
        }
    }

    /// True when an active drag gesture (`proposedFrame`, `cursor`) is inside `screen`'s notch drop target.
    public static func isInDropZone(
        proposedFrame: PanelRect,
        cursor: PanelPoint,
        on screen: ScreenVisibleArea,
        in screens: [ScreenVisibleArea]
    ) -> Bool {
        guard !hasTopNeighborAboveIsland(on: screen, in: screens) else { return false }
        let island = islandRect(for: screen)
        let topEdge = effectiveTopEdge(for: screen)

        let minX = max(screen.frame.minX, island.minX - dropHorizontalPadding)
        let maxX = min(screen.frame.maxX, island.maxX + dropHorizontalPadding)
        let cursorInX = cursor.x >= minX && cursor.x <= maxX
        let panelCenterInX = proposedFrame.midX >= minX && proposedFrame.midX <= maxX
        guard cursorInX || panelCenterInX else { return false }

        let cursorNearTop = cursor.y >= topEdge - dropCursorBelowEdge && cursor.y <= screen.frame.maxY + 12
        let panelPushedUp = proposedFrame.maxY >= topEdge + dropPanelPushPastEdge
        return cursorNearTop || panelPushedUp
    }

    /// Resolves which screen (if any) will capture a drag drop into its notch zone.
    public static func dropTargetScreen(
        proposedFrame: PanelRect,
        cursor: PanelPoint,
        in screens: [ScreenVisibleArea]
    ) -> ScreenVisibleArea? {
        guard !screens.isEmpty else { return nil }
        let active = screens.first { $0.frame.contains(cursor) }
            ?? PanelPlacement.screenContainingMost(of: proposedFrame, in: screens, fallbackCursor: cursor)
        guard let active else { return nil }
        return isInDropZone(proposedFrame: proposedFrame, cursor: cursor, on: active, in: screens)
            ? active
            : nil
    }

    /// Hover zone around the notch that summons the hidden panel.
    public static func revealTriggerRect(on screen: ScreenVisibleArea) -> PanelRect {
        let island = islandRect(for: screen)
        let topEdge = effectiveTopEdge(for: screen)
        let minX = max(screen.frame.minX, island.minX - revealHorizontalPadding)
        let maxX = min(screen.frame.maxX, island.maxX + revealHorizontalPadding)
        let minY = topEdge - revealBelowEdge
        let maxY = screen.frame.maxY + 4
        return PanelRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Hysteresis zone the pointer must exit after docking so releasing inside the notch
    /// does not immediately re-summon the panel before the user moves away.
    public static func rearmExitRect(on screen: ScreenVisibleArea) -> PanelRect {
        let island = islandRect(for: screen)
        let topEdge = effectiveTopEdge(for: screen)
        let minX = max(screen.frame.minX, island.minX - rearmExitHorizontalPadding)
        let maxX = min(screen.frame.maxX, island.maxX + rearmExitHorizontalPadding)
        let minY = topEdge - rearmExitBelowEdge
        let maxY = screen.frame.maxY + 8
        return PanelRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Continuous safe corridor spanning from the top notch seamlessly down around `panelFrame`,
    /// ensuring zero dead gap when sliding the mouse from the notch onto the revealed panel.
    public static func keepVisibleRect(panelFrame: PanelRect, on screen: ScreenVisibleArea) -> PanelRect {
        let trigger = revealTriggerRect(on: screen)
        let minX = max(screen.frame.minX, min(trigger.minX, panelFrame.minX - keepVisiblePadding))
        let maxX = min(screen.frame.maxX, max(trigger.maxX, panelFrame.maxX + keepVisiblePadding))
        let minY = max(screen.frame.minY, min(trigger.minY, panelFrame.minY - keepVisiblePadding))
        let maxY = max(trigger.maxY, screen.frame.maxY + 4)
        return PanelRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Target frame when the docked panel emerges below the notch.
    public static func revealedFrame(
        size: PanelSize,
        on screen: ScreenVisibleArea,
        edgeMargin: Double = PanelPlacement.defaultEdgeMargin
    ) -> PanelRect {
        let island = islandRect(for: screen)
        let topAnchor = min(screen.visibleFrame.maxY, effectiveTopEdge(for: screen)) - revealedTopInset
        let raw = PanelRect(
            x: island.midX - size.width / 2,
            y: topAnchor - size.height,
            width: size.width,
            height: size.height
        )
        return PanelPlacement.clampToVisible(raw, in: screen.visibleFrame, edgeMargin: edgeMargin)
    }

    /// Upward-tucked endpoint used when animating into or emerging from the notch.
    public static func hiddenTuckFrame(
        size: PanelSize,
        on screen: ScreenVisibleArea,
        edgeMargin: Double = PanelPlacement.defaultEdgeMargin
    ) -> PanelRect {
        let shown = revealedFrame(size: size, on: screen, edgeMargin: edgeMargin)
        let lift = min(max(size.height, 36), 64)
        return PanelRect(
            x: shown.x,
            y: (shown.y + lift).rounded(),
            width: shown.width,
            height: shown.height
        )
    }

    /// Resolves the active display for a docked panel, falling back gracefully if an external display disconnects.
    public static func resolveDockedScreen(
        dockDisplayID: UInt32,
        in screens: [ScreenVisibleArea],
        fallbackDisplayID: UInt32? = nil
    ) -> ScreenVisibleArea? {
        if let exact = screens.first(where: { $0.displayID == dockDisplayID }) {
            return exact
        }
        if let fallbackDisplayID, let fallback = screens.first(where: { $0.displayID == fallbackDisplayID }) {
            return fallback
        }
        return screens.first
    }
}

/// Deterministic state machine governing hover-dwell reveal, post-dock cursor-exit re-arming,
/// and grace-period auto-hide for a notch-docked floating panel.
public struct NotchHoverMachine: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case scheduleRevealCheck(afterSeconds: Double)
        case reveal(displayID: UInt32)
        case scheduleHideCheck(afterSeconds: Double)
        case hide(displayID: UInt32)
    }

    public private(set) var mode: NotchDockMode = .floating
    public private(set) var requiresCursorExitBeforeReveal: Bool = false
    public private(set) var revealEnteredAt: Double?
    public private(set) var hideStartedAt: Double?

    /// True while the pointer is actively dwelling inside the notch trigger zone awaiting reveal.
    public var isHoveringRevealTrigger: Bool {
        mode.isHidden && !requiresCursorExitBeforeReveal && revealEnteredAt != nil
    }

    public init() {}

    /// Enters `.dockedHidden` on `screen`. If the pointer is currently near the notch (e.g. right
    /// after releasing a drag), requires it to exit the hysteresis zone before the next reveal arms.
    public mutating func dockAndHide(on screen: ScreenVisibleArea, cursor: PanelPoint?) {
        mode = .dockedHidden(displayID: screen.displayID)
        revealEnteredAt = nil
        hideStartedAt = nil
        if let cursor {
            requiresCursorExitBeforeReveal = NotchDockPolicy.rearmExitRect(on: screen).contains(cursor)
        } else {
            requiresCursorExitBeforeReveal = false
        }
    }

    /// Enters `.dockedRevealed` on `screen` (e.g. via shortcut, voice, launch restore, or confirmation).
    public mutating func dockRevealed(on screen: ScreenVisibleArea) {
        mode = .dockedRevealed(displayID: screen.displayID)
        requiresCursorExitBeforeReveal = false
        revealEnteredAt = nil
        hideStartedAt = nil
    }

    /// Leaves notch auto-hide mode and returns to normal free-floating behavior.
    public mutating func undock() {
        mode = .floating
        requiresCursorExitBeforeReveal = false
        revealEnteredAt = nil
        hideStartedAt = nil
    }

    /// Evaluates cursor position and interaction locks at monotonic timestamp `now` (seconds).
    public mutating func tick(
        cursor: PanelPoint,
        panelFrame: PanelRect,
        screens: [ScreenVisibleArea],
        now: Double,
        keepOpen: Bool,
        isSyntheticCursor: Bool = false
    ) -> Action {
        switch mode {
        case .floating:
            return .none

        case .dockedHidden(let displayID):
            guard !isSyntheticCursor else {
                revealEnteredAt = nil
                return .none
            }
            guard let screen = NotchDockPolicy.resolveDockedScreen(dockDisplayID: displayID, in: screens) else {
                return .none
            }
            if screen.displayID != displayID {
                mode = .dockedHidden(displayID: screen.displayID)
            }

            if requiresCursorExitBeforeReveal {
                if !NotchDockPolicy.rearmExitRect(on: screen).contains(cursor) {
                    requiresCursorExitBeforeReveal = false
                } else {
                    revealEnteredAt = nil
                    return .none
                }
            }

            if NotchDockPolicy.revealTriggerRect(on: screen).contains(cursor) {
                if let entered = revealEnteredAt {
                    let elapsed = now - entered
                    if elapsed >= NotchDockPolicy.revealDwellSeconds {
                        mode = .dockedRevealed(displayID: screen.displayID)
                        revealEnteredAt = nil
                        hideStartedAt = nil
                        return .reveal(displayID: screen.displayID)
                    }
                    return .scheduleRevealCheck(afterSeconds: max(0.01, NotchDockPolicy.revealDwellSeconds - elapsed))
                } else {
                    revealEnteredAt = now
                    return .scheduleRevealCheck(afterSeconds: NotchDockPolicy.revealDwellSeconds)
                }
            } else {
                revealEnteredAt = nil
                return .none
            }

        case .dockedRevealed(let displayID):
            guard let screen = NotchDockPolicy.resolveDockedScreen(dockDisplayID: displayID, in: screens) else {
                return .none
            }
            if screen.displayID != displayID {
                mode = .dockedRevealed(displayID: screen.displayID)
            }

            let cursorInCorridor = !isSyntheticCursor
                && NotchDockPolicy.keepVisibleRect(panelFrame: panelFrame, on: screen).contains(cursor)
            if keepOpen || cursorInCorridor {
                hideStartedAt = nil
                return .none
            }

            if let started = hideStartedAt {
                let elapsed = now - started
                if elapsed >= NotchDockPolicy.hideGraceSeconds {
                    mode = .dockedHidden(displayID: screen.displayID)
                    requiresCursorExitBeforeReveal = NotchDockPolicy.rearmExitRect(on: screen).contains(cursor)
                    revealEnteredAt = nil
                    hideStartedAt = nil
                    return .hide(displayID: screen.displayID)
                }
                return .scheduleHideCheck(afterSeconds: max(0.01, NotchDockPolicy.hideGraceSeconds - elapsed))
            } else {
                hideStartedAt = now
                return .scheduleHideCheck(afterSeconds: NotchDockPolicy.hideGraceSeconds)
            }
        }
    }
}
