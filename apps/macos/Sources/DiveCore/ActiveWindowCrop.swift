import Foundation

/// Lightweight, platform-independent rectangle used for pure window-crop calculations in `DiveCore`.
public struct CropBox: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public func intersection(_ other: CropBox) -> CropBox? {
        let nx = max(minX, other.minX)
        let ny = max(minY, other.minY)
        let mx = min(maxX, other.maxX)
        let my = min(maxY, other.maxY)
        guard mx > nx, my > ny else { return nil }
        return CropBox(x: nx, y: ny, width: mx - nx, height: my - ny)
    }
}

/// Computes an automatic active-window crop rectangle inside a high-resolution display so vision models
/// see 1.5x–3x larger UI details without losing full-display background capture or app-switching ability.
public enum ActiveWindowCrop {
    /// Minimum active window size eligible for auto-cropping (avoids cropping to tiny popovers/tooltips
    /// while still cropping compact macOS utilities such as Calculator ~232x322pt).
    public static let minWindowWidth: Double = 200
    public static let minWindowHeight: Double = 240
    /// If the active window already covers >= 82% of the display, keep full display (includes menu bar).
    public static let maxAreaCoverageRatio: Double = 0.82
    /// Breathing margin (pt) added around the active window so edge dropdowns/search popups stay visible.
    public static let defaultMargin: Double = 24

    public static func compute(display: CropBox, window: CropBox?, margin: Double = defaultMargin) -> CropBox? {
        guard display.width > 1, display.height > 1, let window else { return nil }
        guard window.width >= minWindowWidth, window.height >= minWindowHeight else { return nil }
        guard let visible = display.intersection(window) else { return nil }

        // Require at least 60% of the active window to reside on this display (guards multi-monitor mismatch).
        guard window.area > 0, (visible.area / window.area) >= 0.60 else { return nil }

        // Already maximized / fullscreen: cropping adds negligible detail while hiding menu bar context.
        guard (visible.area / display.area) < maxAreaCoverageRatio else { return nil }

        let expanded = CropBox(
            x: visible.minX - margin,
            y: visible.minY - margin,
            width: visible.width + margin * 2,
            height: visible.height + margin * 2
        )
        guard let clamped = display.intersection(expanded) else { return nil }

        let rx = floor(clamped.minX)
        let ry = floor(clamped.minY)
        let rMaxX = min(display.maxX, ceil(clamped.maxX))
        let rMaxY = min(display.maxY, ceil(clamped.maxY))
        let rw = rMaxX - rx
        let rh = rMaxY - ry
        guard rw >= minWindowWidth, rh >= minWindowHeight else { return nil }
        return CropBox(x: rx, y: ry, width: rw, height: rh)
    }
}
