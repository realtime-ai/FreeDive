import Foundation

/// AppKit-space point (origin at bottom-left of primary display, Y increases upward).
public struct PanelPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// AppKit-space size in points.
public struct PanelSize: Codable, Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// AppKit-space rectangle (origin at bottom-left, Y increases upward).
public struct PanelRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var origin: PanelPoint { PanelPoint(x: x, y: y) }
    public var size: PanelSize { PanelSize(width: width, height: height) }
    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var midX: Double { x + width / 2 }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height / 2 }
    public var area: Double { max(0, width) * max(0, height) }

    public func contains(_ point: PanelPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    public func intersection(_ other: PanelRect) -> PanelRect? {
        let ix1 = max(minX, other.minX)
        let iy1 = max(minY, other.minY)
        let ix2 = min(maxX, other.maxX)
        let iy2 = min(maxY, other.maxY)
        guard ix2 > ix1, iy2 > iy1 else { return nil }
        return PanelRect(x: ix1, y: iy1, width: ix2 - ix1, height: iy2 - iy1)
    }
}

/// Display geometry in AppKit coordinates (Y increases upward).
public struct ScreenVisibleArea: Equatable, Sendable {
    public var displayID: UInt32
    /// Full display bounds.
    public var frame: PanelRect
    /// Usable area excluding menu bar and Dock.
    public var visibleFrame: PanelRect
    /// Hardware camera notch rectangle in AppKit coordinates when present (e.g. MacBook Pro).
    public var notchRect: PanelRect?

    public init(
        displayID: UInt32,
        frame: PanelRect,
        visibleFrame: PanelRect,
        notchRect: PanelRect? = nil
    ) {
        self.displayID = displayID
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.notchRect = notchRect
    }
}

/// Persisted user-chosen anchor for the floating OhMyDive panel.
///
/// Anchoring on `(midXOffset, topInset)` keeps the top-center of the panel pinned as its height
/// changes (Settings open/close, task progress growth, compact <-> expand) while temporary screen-edge
/// clamps never overwrite the user's intended drop point.
public struct SavedPanelAnchor: Codable, Equatable, Sendable {
    public var displayID: UInt32
    /// Horizontal center offset from `visibleFrame.minX`, in points.
    public var midXOffset: Double
    /// Vertical distance down from `visibleFrame.maxY` to `panel.maxY`, in points.
    public var topInset: Double
    /// Normalized center X (`0...1`) across `visibleFrame.width` for display changes.
    public var normalizedMidX: Double
    /// Normalized top inset (`0...1`) across `visibleFrame.height` for display changes.
    public var normalizedTopInset: Double

    public init(
        displayID: UInt32,
        midXOffset: Double,
        topInset: Double,
        normalizedMidX: Double,
        normalizedTopInset: Double
    ) {
        self.displayID = displayID
        self.midXOffset = midXOffset
        self.topInset = topInset
        self.normalizedMidX = normalizedMidX
        self.normalizedTopInset = normalizedTopInset
    }
}

/// Pure positioning, clamping, and multi-display drag rules for the macOS floating panel.
public enum PanelPlacement {
    /// Default gap below the menu bar when the panel has not been moved by the user.
    public static let defaultTopInset: Double = 12
    /// Minimum margin kept between the panel and the screen visible bounds.
    public static let defaultEdgeMargin: Double = 6
    /// Pointer travel (points) before a press turns into a window drag rather than a click.
    public static let dragThreshold: Double = 4

    /// Default top-center frame on `screen` when the user has not dragged the panel (or after reset).
    public static func defaultFrame(
        size: PanelSize,
        on screen: ScreenVisibleArea,
        topInset: Double = defaultTopInset,
        edgeMargin: Double = defaultEdgeMargin
    ) -> PanelRect {
        let visible = screen.visibleFrame
        let raw = PanelRect(
            x: visible.midX - size.width / 2,
            y: visible.maxY - topInset - size.height,
            width: size.width,
            height: size.height
        )
        return clampToVisible(raw, in: visible, edgeMargin: edgeMargin)
    }

    /// Captures a persistent anchor from a panel frame settled on `screen`.
    public static func makeAnchor(for frame: PanelRect, on screen: ScreenVisibleArea) -> SavedPanelAnchor {
        let visible = screen.visibleFrame
        let midXOffset = frame.midX - visible.minX
        let topInset = visible.maxY - frame.maxY
        let normX = visible.width > 1 ? clamp01(midXOffset / visible.width) : 0.5
        let normTop = visible.height > 1 ? clamp01(topInset / visible.height) : 0
        return SavedPanelAnchor(
            displayID: screen.displayID,
            midXOffset: midXOffset,
            topInset: topInset,
            normalizedMidX: normX,
            normalizedTopInset: normTop
        )
    }

    /// Resolves the target panel frame for a given `size`, honoring the user's saved anchor while
    /// keeping the entire panel comfortably inside visible screen bounds.
    public static func resolveFrame(
        size: PanelSize,
        anchor: SavedPanelAnchor?,
        screens: [ScreenVisibleArea],
        preferredDisplayID: UInt32? = nil,
        fallbackDisplayID: UInt32? = nil,
        topInset: Double = defaultTopInset,
        edgeMargin: Double = defaultEdgeMargin
    ) -> (frame: PanelRect, resolvedDisplayID: UInt32) {
        guard !screens.isEmpty else {
            return (PanelRect(x: 0, y: 0, width: size.width, height: size.height), 0)
        }

        func screen(for id: UInt32?) -> ScreenVisibleArea? {
            guard let id else { return nil }
            return screens.first { $0.displayID == id }
        }

        guard let anchor else {
            let target = screen(for: preferredDisplayID)
                ?? screen(for: fallbackDisplayID)
                ?? screens[0]
            return (
                defaultFrame(size: size, on: target, topInset: topInset, edgeMargin: edgeMargin),
                target.displayID
            )
        }

        // Explicit cross-display summon (e.g. shortcut pressed while cursor is on another monitor).
        if let preferredID = preferredDisplayID,
           preferredID != anchor.displayID,
           let target = screen(for: preferredID) {
            let frame = proportionalFrame(size: size, anchor: anchor, on: target, edgeMargin: edgeMargin)
            return (frame, target.displayID)
        }

        // Same display still connected: honor exact point offsets.
        if let savedScreen = screen(for: anchor.displayID) {
            let visible = savedScreen.visibleFrame
            let raw = PanelRect(
                x: visible.minX + anchor.midXOffset - size.width / 2,
                y: visible.maxY - anchor.topInset - size.height,
                width: size.width,
                height: size.height
            )
            return (clampToVisible(raw, in: visible, edgeMargin: edgeMargin), savedScreen.displayID)
        }

        // Previously used external display was disconnected: restore proportionally on fallback display.
        let target = screen(for: preferredDisplayID)
            ?? screen(for: fallbackDisplayID)
            ?? screens[0]
        let frame = proportionalFrame(size: size, anchor: anchor, on: target, edgeMargin: edgeMargin)
        return (frame, target.displayID)
    }

    /// Clamps `frame` strictly inside `visible` with `edgeMargin`, gracefully handling small screens
    /// whose width or height is smaller than the panel itself (keeping the header reachable below the menu bar).
    public static func clampToVisible(
        _ frame: PanelRect,
        in visible: PanelRect,
        edgeMargin: Double = defaultEdgeMargin
    ) -> PanelRect {
        let minX = visible.minX + edgeMargin
        let maxX = visible.maxX - edgeMargin - frame.width
        let x: Double
        if maxX >= minX {
            x = min(max(frame.x, minX), maxX)
        } else {
            x = visible.midX - frame.width / 2
        }

        let minY = visible.minY + edgeMargin
        let maxY = visible.maxY - edgeMargin - frame.height
        let y: Double
        if maxY >= minY {
            y = min(max(frame.y, minY), maxY)
        } else {
            // Keep top edge flush below the menu bar so controls stay accessible.
            y = visible.maxY - frame.height
        }

        return PanelRect(x: x.rounded(), y: y.rounded(), width: frame.width, height: frame.height)
    }

    /// Constrains a live drag frame so the panel never hides behind the menu bar or leaves the
    /// outer screen perimeter, while staying completely free to cross seams between adjacent displays.
    public static func clampForLiveDrag(
        proposedFrame: PanelRect,
        screens: [ScreenVisibleArea],
        cursor: PanelPoint,
        edgeMargin: Double = defaultEdgeMargin,
        allowTopNotchFlush: Bool = false
    ) -> PanelRect {
        guard !screens.isEmpty else { return proposedFrame }
        guard let active = activeScreen(for: cursor, fallbackFrame: proposedFrame, in: screens) else {
            return proposedFrame
        }
        let visible = active.visibleFrame
        let others = screens.filter { $0.displayID != active.displayID }
        let seamTolerance: Double = 4

        let hasLeftNeighbor = others.contains { other in
            other.frame.maxX <= active.frame.minX + seamTolerance
                && other.frame.minY < proposedFrame.maxY
                && other.frame.maxY > proposedFrame.minY
        }
        let hasRightNeighbor = others.contains { other in
            other.frame.minX >= active.frame.maxX - seamTolerance
                && other.frame.minY < proposedFrame.maxY
                && other.frame.maxY > proposedFrame.minY
        }
        let hasTopNeighbor = others.contains { other in
            other.frame.minY >= active.frame.maxY - seamTolerance
                && other.frame.minX < proposedFrame.maxX
                && other.frame.maxX > proposedFrame.minX
        }
        let hasBottomNeighbor = others.contains { other in
            other.frame.maxY <= active.frame.minY + seamTolerance
                && other.frame.minX < proposedFrame.maxX
                && other.frame.maxX > proposedFrame.minX
        }

        var x = proposedFrame.x
        let minX = visible.minX + edgeMargin
        let maxX = visible.maxX - edgeMargin - proposedFrame.width
        if !hasLeftNeighbor && !hasRightNeighbor {
            x = maxX >= minX ? min(max(x, minX), maxX) : (visible.midX - proposedFrame.width / 2)
        } else {
            if !hasLeftNeighbor { x = max(x, minX) }
            if !hasRightNeighbor { x = min(x, maxX) }
        }

        var y = proposedFrame.y
        let minY = visible.minY + edgeMargin
        let topEdgeMargin = allowTopNotchFlush ? 0 : edgeMargin
        let maxY = visible.maxY - topEdgeMargin - proposedFrame.height
        if !hasTopNeighbor && !hasBottomNeighbor {
            y = maxY >= minY ? min(max(y, minY), maxY) : (visible.maxY - proposedFrame.height)
        } else {
            if !hasBottomNeighbor { y = max(y, minY) }
            if !hasTopNeighbor { y = min(y, maxY) }
        }

        return PanelRect(x: x, y: y, width: proposedFrame.width, height: proposedFrame.height)
    }

    /// Settles a dropped panel onto the single screen containing the majority of its area
    /// (preventing split-bezel artifacts across mixed-DPI displays) and returns its clamped frame.
    public static func settleAfterDrag(
        frame: PanelRect,
        screens: [ScreenVisibleArea],
        cursor: PanelPoint?,
        edgeMargin: Double = defaultEdgeMargin
    ) -> (frame: PanelRect, screen: ScreenVisibleArea)? {
        guard let target = screenContainingMost(of: frame, in: screens, fallbackCursor: cursor) else {
            return nil
        }
        let clamped = clampToVisible(frame, in: target.visibleFrame, edgeMargin: edgeMargin)
        return (clamped, target)
    }

    /// Returns the screen overlapping the largest area of `frame`, falling back to `fallbackCursor`
    /// or nearest screen center.
    public static func screenContainingMost(
        of frame: PanelRect,
        in screens: [ScreenVisibleArea],
        fallbackCursor: PanelPoint? = nil
    ) -> ScreenVisibleArea? {
        guard !screens.isEmpty else { return nil }
        var best: (screen: ScreenVisibleArea, overlap: Double)?
        for s in screens {
            if let inter = s.frame.intersection(frame), inter.area > 0 {
                if best == nil || inter.area > best!.overlap {
                    best = (s, inter.area)
                }
            }
        }
        if let best { return best.screen }
        if let cursor = fallbackCursor, let hit = screens.first(where: { $0.frame.contains(cursor) }) {
            return hit
        }
        let ref = fallbackCursor ?? PanelPoint(x: frame.midX, y: frame.midY)
        return screens.min { a, b in
            hypot(a.frame.midX - ref.x, a.frame.midY - ref.y) < hypot(b.frame.midX - ref.x, b.frame.midY - ref.y)
        }
    }

    private static func activeScreen(
        for cursor: PanelPoint,
        fallbackFrame: PanelRect,
        in screens: [ScreenVisibleArea]
    ) -> ScreenVisibleArea? {
        if let containing = screens.first(where: { $0.frame.contains(cursor) }) {
            return containing
        }
        return screenContainingMost(of: fallbackFrame, in: screens, fallbackCursor: cursor)
    }

    private static func proportionalFrame(
        size: PanelSize,
        anchor: SavedPanelAnchor,
        on screen: ScreenVisibleArea,
        edgeMargin: Double
    ) -> PanelRect {
        let visible = screen.visibleFrame
        let raw = PanelRect(
            x: visible.minX + anchor.normalizedMidX * visible.width - size.width / 2,
            y: visible.maxY - anchor.normalizedTopInset * visible.height - size.height,
            width: size.width,
            height: size.height
        )
        return clampToVisible(raw, in: visible, edgeMargin: edgeMargin)
    }

    private static func clamp01(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}
