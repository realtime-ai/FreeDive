import AppKit
import DiveCore

enum TargetGeometry {
    struct Stale: Error { let reason: String }

    // The far edge belongs to the adjacent display, including when its origin is negative.
    static func point(_ x: Int, _ y: Int, in rect: CGRect) -> CGPoint? {
        guard (0...1000).contains(x), (0...1000).contains(y), rect.width >= 1, rect.height >= 1 else { return nil }
        return CGPoint(x: min(rect.maxX - 1, rect.minX + rect.width * CGFloat(x) / 1000),
                       y: min(rect.maxY - 1, rect.minY + rect.height * CGFloat(y) / 1000))
    }

    static func windowMatches(_ id: CGWindowID, rect: CGRect) -> Bool {
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let row = rows.first, row[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let actual = CGRect(dictionaryRepresentation: bounds) else { return false }
        return actual == rect
    }

    static func matches(_ element: ResolvedElement) -> Bool {
        guard element.model.enabled else { return false }
        let attrs = AccessibilityReader.readAttributes(element.axElement, [
            kAXPositionAttribute as String,
            kAXSizeAttribute as String,
            kAXEnabledAttribute as String
        ])
        guard let live = AccessibilityReader.rectFromAttributes(attrs),
              abs(live.midX - element.screenRect.midX) <= 2, abs(live.midY - element.screenRect.midY) <= 2,
              abs(live.width - element.screenRect.width) <= 2, abs(live.height - element.screenRect.height) <= 2,
              (attrs[kAXEnabledAttribute as String] as? Bool) != false else { return false }
        return true
    }

    // A small menu or list row can move without crossing the full-frame change threshold.
    static func unchanged(at point: CGPoint, in rect: CGRect, from before: CGImage, to after: CGImage) -> Bool {
        guard rect.contains(point), before.width == after.width, before.height == after.height else { return false }
        if before === after { return true }
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        let patch = CGRect(x: x*CGFloat(before.width)-22, y: y*CGFloat(before.height)-16, width: 44, height: 32)
            .integral.intersection(CGRect(x: 0, y: 0, width: before.width, height: before.height))
        func pixels(_ image: CGImage) -> [UInt8]? {
            guard let part = image.cropping(to: patch) else { return nil }
            var rgba = [UInt8](repeating: 0, count: part.width*part.height*4)
            return rgba.withUnsafeMutableBytes { bytes -> Bool in
                guard let ctx = CGContext(data: bytes.baseAddress, width: part.width, height: part.height, bitsPerComponent: 8,
                    bytesPerRow: part.width*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
                return true
            } ? rgba : nil
        }
        guard let a = pixels(before), let b = pixels(after), a.count == b.count, !a.isEmpty else { return false }
        var changed = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            if (0..<3).contains(where: { abs(Int(a[i+$0]) - Int(b[i+$0])) > 38 }) { changed += 1 }
        }
        return changed * 100 < a.count / 4 * 12
    }
}
