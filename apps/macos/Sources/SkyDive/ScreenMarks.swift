import AppKit
import DiveCore

/// Local image annotations drawn ONLY into the JPEG sent to the vision model (never shown on screen):
/// 1) Faint 100..900 normalized coordinate ruler grid + edge tick labels so raw (x, y) estimates stay accurate.
/// 2) Non-overlapping red `#id` badges anchored to live AX controls.
/// 3) Optional orange `✕` crosshair showing the last missed click so the model visually self-corrects.
@MainActor
enum ScreenMarks {
    struct Mark {
        let id: Int
        let box: CGRect // top-left image coordinates
    }
    struct Rendered {
        let jpeg: Data
        let marks: [Mark]
    }

    static func render(
        _ image: CGImage,
        snapshot: AccessibilitySnapshot,
        maxWidth: CGFloat,
        quality: CGFloat,
        lastMissedClick: (x: Int, y: Int)? = nil
    ) -> Rendered? {
        let area = snapshot.windowRect
        guard area.width > 0, area.height > 0 else { return nil }
        let w = min(CGFloat(image.width), maxWidth)
        let h = ceil(CGFloat(image.height) * w / CGFloat(image.width))
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)

        let controls = snapshot.elements.compactMap { item -> (Int, CGRect)? in
            let r = item.screenRect
            guard item.model.enabled, area.contains(CGPoint(x: r.midX, y: r.midY)),
                  item.model.role != "AXHeading", r.width >= 6, r.height >= 6 else { return nil }
            let box = CGRect(x: (r.minX-area.minX)*w/area.width, y: (r.minY-area.minY)*h/area.height,
                             width: r.width*w/area.width, height: r.height*h/area.height)
            return (item.model.id, box)
        }
        var marks = [Mark]()
        for (id, box) in controls {
            let size = CGSize(width: id < 10 ? 14 : 19, height: 16)
            let left = box.minX - size.width - 1
            let y = box.midY - size.height / 2
            let candidates = [CGPoint(x: left, y: y), CGPoint(x: box.maxX + 1, y: y),
                              CGPoint(x: box.midX - size.width/2, y: box.minY - size.height - 1)]
            for p in candidates {
                let badge = CGRect(origin: CGPoint(x: p.x.rounded(), y: p.y.rounded()), size: size)
                guard canvas.contains(badge),
                      !marks.contains(where: { $0.box.insetBy(dx: -1, dy: -1).intersects(badge) }),
                      !controls.contains(where: { $0.1.intersects(badge) }) else { continue }
                marks.append(Mark(id: id, box: badge))
                break
            }
        }

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w), pixelsHigh: Int(h),
              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = ctx
        let cg = ctx.cgContext
        cg.interpolationQuality = .high
        cg.draw(image, in: canvas)

        // 1. Subtle 0..1000 coordinate ruler grid (every 100 units) + compact edge labels.
        cg.saveGState()
        cg.setStrokeColor(NSColor(srgbRed: 0.0, green: 0.65, blue: 0.95, alpha: 0.22).cgColor)
        cg.setLineWidth(1.0)
        cg.setLineDash(phase: 0, lengths: [4, 4])
        for tick in stride(from: 100, through: 900, by: 100) {
            let xPos = (w * CGFloat(tick) / 1000.0).rounded() + 0.5
            cg.move(to: CGPoint(x: xPos, y: 0))
            cg.addLine(to: CGPoint(x: xPos, y: h))

            let yPos = (h - h * CGFloat(tick) / 1000.0).rounded() + 0.5
            cg.move(to: CGPoint(x: 0, y: yPos))
            cg.addLine(to: CGPoint(x: w, y: yPos))
        }
        cg.strokePath()
        cg.restoreGState()

        let tickStyle: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        for tick in stride(from: 100, through: 900, by: 100) {
            let label = String(tick) as NSString
            let sz = label.size(withAttributes: tickStyle)
            let padW = sz.width + 4
            let padH = sz.height + 1

            // Top edge X ruler pill
            let tx = min(max(2, (w * CGFloat(tick) / 1000.0) - padW / 2), w - padW - 2)
            let topPill = CGRect(x: tx, y: h - padH - 1, width: padW, height: padH)
            NSColor(srgbRed: 0.05, green: 0.16, blue: 0.30, alpha: 0.78).setFill()
            topPill.fill()
            label.draw(at: CGPoint(x: topPill.minX + 2, y: topPill.minY + 0.5), withAttributes: tickStyle)

            // Left edge Y ruler pill
            let ly = min(max(2, (h - h * CGFloat(tick) / 1000.0) - padH / 2), h - padH - 2)
            let leftPill = CGRect(x: 1, y: ly, width: padW, height: padH)
            NSColor(srgbRed: 0.05, green: 0.16, blue: 0.30, alpha: 0.78).setFill()
            leftPill.fill()
            label.draw(at: CGPoint(x: leftPill.minX + 2, y: leftPill.minY + 0.5), withAttributes: tickStyle)
        }

        // 2. Red Set-of-Marks `#id` badges next to AX controls.
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                                                   .foregroundColor: NSColor.white]
        for mark in marks {
            let r = CGRect(x: mark.box.minX, y: h - mark.box.maxY, width: mark.box.width, height: mark.box.height)
            NSColor(srgbRed: 0.74, green: 0.08, blue: 0.26, alpha: 1).setFill()
            r.fill()
            let text = String(mark.id) as NSString
            let size = text.size(withAttributes: style)
            text.draw(at: CGPoint(x: r.midX-size.width/2, y: r.midY-size.height/2), withAttributes: style)
        }

        // 3. Optional orange crosshair showing the previous missed coordinate click.
        if let missed = lastMissedClick, (0...1000).contains(missed.x), (0...1000).contains(missed.y) {
            let mx = w * CGFloat(missed.x) / 1000.0
            let my = h - h * CGFloat(missed.y) / 1000.0
            cg.saveGState()
            cg.setStrokeColor(NSColor(srgbRed: 1.0, green: 0.45, blue: 0.0, alpha: 0.95).cgColor)
            cg.setLineWidth(2.5)
            cg.strokeEllipse(in: CGRect(x: mx - 10, y: my - 10, width: 20, height: 20))
            cg.move(to: CGPoint(x: mx - 7, y: my - 7))
            cg.addLine(to: CGPoint(x: mx + 7, y: my + 7))
            cg.move(to: CGPoint(x: mx - 7, y: my + 7))
            cg.addLine(to: CGPoint(x: mx + 7, y: my - 7))
            cg.strokePath()
            cg.restoreGState()
        }

        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else { return nil }
        return Rendered(jpeg: jpeg, marks: marks)
    }
}
