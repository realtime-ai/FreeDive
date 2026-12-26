import Foundation

/// Pure metadata for a connected display (Quartz top-left global coordinate frame).
public struct DisplayInfo: Equatable, Sendable {
    public let id: UInt32
    /// 1-based user-facing display index (1 = primary when available).
    public let index: Int
    public let isPrimary: Bool
    public let frame: CropBox
    /// Human-readable relative position (e.g. "主屏", "上屏", "右屏", "左屏", "下屏").
    public let spatialLabel: String
    /// Compact summaries of visible top windows on this display (e.g. `Chrome「Home / X」`).
    public let topWindows: [String]

    public init(
        id: UInt32,
        index: Int,
        isPrimary: Bool,
        frame: CropBox,
        spatialLabel: String = "",
        topWindows: [String] = []
    ) {
        self.id = id
        self.index = index
        self.isPrimary = isPrimary
        self.frame = frame
        self.spatialLabel = spatialLabel
        self.topWindows = topWindows
    }

    public var sizeLabel: String { "\(Int(frame.width))×\(Int(frame.height))" }
}

/// Pure multi-display geometry, spatial labeling, coordinate conversion, and prompt inventory helpers.
public enum DisplayLayout {
    /// Orders displays (primary first, then left-to-right / top-to-bottom), assigns 1-based indices,
    /// and computes intuitive Chinese spatial labels relative to the primary display.
    public static func normalize(_ raw: [DisplayInfo]) -> [DisplayInfo] {
        guard !raw.isEmpty else { return [] }
        let sorted = raw.sorted { a, b in
            if a.isPrimary != b.isPrimary { return a.isPrimary }
            if abs(a.frame.minX - b.frame.minX) > 40 { return a.frame.minX < b.frame.minX }
            return a.frame.minY < b.frame.minY
        }
        let primary = sorted.first(where: \.isPrimary) ?? sorted[0]
        let pCenterX = primary.frame.minX + primary.frame.width / 2
        let pCenterY = primary.frame.minY + primary.frame.height / 2

        return sorted.enumerated().map { offset, d in
            let label: String
            if d.isPrimary {
                label = "主屏"
            } else {
                let cx = d.frame.minX + d.frame.width / 2
                let cy = d.frame.minY + d.frame.height / 2
                let dx = cx - pCenterX
                let dy = cy - pCenterY
                if abs(dy) >= abs(dx) {
                    label = dy < 0 ? "上屏" : "下屏"
                } else {
                    label = dx < 0 ? "左屏" : "右屏"
                }
            }
            return DisplayInfo(
                id: d.id,
                index: offset + 1,
                isPrimary: d.isPrimary,
                frame: d.frame,
                spatialLabel: label,
                topWindows: d.topWindows
            )
        }
    }

    /// Returns the display containing the largest portion of `window` (handles windows straddling a seam).
    public static func displayContaining(window: CropBox, in displays: [DisplayInfo]) -> DisplayInfo? {
        guard !displays.isEmpty, window.area > 0 else { return nil }
        var best: (display: DisplayInfo, overlap: Double)?
        for d in displays {
            guard let inter = d.frame.intersection(window) else { continue }
            if best == nil || inter.area > best!.overlap {
                best = (d, inter.area)
            }
        }
        if let best, best.overlap > 0 { return best.display }
        // Fallback: closest display center if window origin is slightly outside bounds.
        let wx = window.minX + window.width / 2
        let wy = window.minY + window.height / 2
        return displays.min { a, b in
            let da = hypot((a.frame.minX + a.frame.width / 2) - wx, (a.frame.minY + a.frame.height / 2) - wy)
            let db = hypot((b.frame.minX + b.frame.width / 2) - wx, (b.frame.minY + b.frame.height / 2) - wy)
            return da < db
        }
    }

    /// Converts a Quartz top-left global rect (primary display top = 0, Y downward)
    /// into an AppKit bottom-left global rect (primary display bottom = 0, Y upward).
    public static func quartzToAppKit(rect: CropBox, primaryHeight: Double) -> CropBox {
        CropBox(
            x: rect.minX,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Converts an AppKit bottom-left global rect into a Quartz top-left global rect.
    public static func appKitToQuartz(rect: CropBox, primaryHeight: Double) -> CropBox {
        CropBox(
            x: rect.minX,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Formats a compact multi-display overview for the model prompt (empty on single-display setups).
    public static func formatInventory(displays: [DisplayInfo], currentDisplayID: UInt32) -> String {
        guard displays.count > 1 else { return "" }
        let current = displays.first { $0.id == currentDisplayID }
        let header = current.map { "多屏概览（当前画面：屏幕 \($0.index)·\($0.spatialLabel) \($0.sizeLabel)）：" }
            ?? "多屏概览："
        var lines = [header]
        for d in displays {
            let tag = d.id == currentDisplayID ? "当前" : d.spatialLabel
            let wins = d.topWindows.isEmpty ? "桌面/无常规窗口" : d.topWindows.prefix(4).joined(separator: ", ")
            lines.append("- 屏幕 \(d.index) (\(tag), \(d.sizeLabel)): \(wins)")
        }
        return lines.joined(separator: "\n")
    }
}
