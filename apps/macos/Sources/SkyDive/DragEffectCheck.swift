import LiveHarness
import AppKit
import DiveCore

/// End-to-end check of synthetic canvas dragging and multi-point freehand drawing:
/// Opens an own borderless canvas window, starts `TakeoverMonitor`, executes `.drag`
/// and `.drawPath` via `InputController`, and verifies smooth `mouseDown` → `mouseDragged` →
/// `mouseUp` delivery along the exact coordinates with zero false takeover interruptions.
@MainActor
enum DragEffectCheck {
    private final class ProbeCanvasView: NSView {
        var downPoints: [CGPoint] = []
        var dragPoints: [CGPoint] = []
        var upPoints: [CGPoint] = []

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        private func localPoint(_ event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }

        override func mouseDown(with event: NSEvent) {
            downPoints.append(localPoint(event))
        }

        override func mouseDragged(with event: NSEvent) {
            dragPoints.append(localPoint(event))
        }

        override func mouseUp(with event: NSEvent) {
            upPoints.append(localPoint(event))
        }
    }

    static func run() async -> Bool {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            print("DRAG_EFFECT FAILED no screen")
            return false
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let targetAppKit = NSRect(x: screen.frame.midX - 200, y: screen.frame.midY - 150, width: 400, height: 300)
        let canvas = ProbeCanvasView(frame: NSRect(origin: .zero, size: targetAppKit.size))
        let probe = NSWindow(contentRect: targetAppKit, styleMask: [.borderless], backing: .buffered, defer: false)
        probe.isOpaque = true
        probe.backgroundColor = .white
        probe.level = .floating
        probe.isReleasedWhenClosed = false
        probe.contentView = canvas
        probe.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(250))

        let quartzFrame = CGRect(
            x: targetAppKit.minX,
            y: primaryHeight - targetAppKit.maxY,
            width: targetAppKit.width,
            height: targetAppKit.height
        )

        let takeover = TakeoverMonitor()
        var takeoverReason: String?
        takeover.start(guideMode: false, graceMs: 100) { reason in
            takeoverReason = reason
        }
        defer {
            takeover.stop()
            probe.close()
        }

        let input = InputController(takeover: takeover)
        let empty = AccessibilitySnapshot(windowRect: quartzFrame, elements: [])
        let myPID = ProcessInfo.processInfo.processIdentifier

        // 1. Simple drag: (200, 300) -> (800, 700) normalized
        do {
            try await input.execute(
                .drag(fromX: 200, fromY: 300, toX: 800, toY: 700, label: "矩形测试"),
                snapshot: empty,
                windowFrame: quartzFrame,
                targetPID: myPID
            )
        } catch {
            print("DRAG_EFFECT FAILED drag execute: \(error.localizedDescription)")
            return false
        }

        // 2. Multi-point freehand path: 4 waypoints
        let pathPts = [
            NormalizedPoint(x: 250, y: 600),
            NormalizedPoint(x: 450, y: 350),
            NormalizedPoint(x: 650, y: 400),
            NormalizedPoint(x: 780, y: 620)
        ]
        do {
            try await input.execute(
                .drawPath(points: pathPts, label: "曲线测试"),
                snapshot: empty,
                windowFrame: quartzFrame,
                targetPID: myPID
            )
        } catch {
            print("DRAG_EFFECT FAILED drawPath execute: \(error.localizedDescription)")
            return false
        }

        try? await Task.sleep(for: .milliseconds(120))

        print("DRAG_EFFECT downs=\(canvas.downPoints.count) drags=\(canvas.dragPoints.count) ups=\(canvas.upPoints.count) takeover=\(takeoverReason ?? "none")")

        guard takeoverReason == nil else {
            print("DRAG_EFFECT FAILED false takeover: \(takeoverReason!)")
            return false
        }
        guard canvas.downPoints.count == 2, canvas.upPoints.count == 2, canvas.dragPoints.count >= 20 else {
            print("DRAG_EFFECT FAILED insufficient pointer events")
            return false
        }
        let expectedDragStart = CGPoint(x: targetAppKit.width * 0.2, y: targetAppKit.height * 0.3)
        let expectedDragEnd = CGPoint(x: targetAppKit.width * 0.8, y: targetAppKit.height * 0.7)
        let startDelta = hypot(canvas.downPoints[0].x - expectedDragStart.x, canvas.downPoints[0].y - expectedDragStart.y)
        let endDelta = hypot(canvas.upPoints[0].x - expectedDragEnd.x, canvas.upPoints[0].y - expectedDragEnd.y)
        print("DRAG_EFFECT drag1 startDelta=\(String(format: "%.1f", startDelta))px endDelta=\(String(format: "%.1f", endDelta))px")
        guard startDelta <= 3 && endDelta <= 3 else {
            print("DRAG_EFFECT FAILED drag1 endpoint mismatch")
            return false
        }
        print("DRAG_EFFECT PASS")
        return true
    }
}
