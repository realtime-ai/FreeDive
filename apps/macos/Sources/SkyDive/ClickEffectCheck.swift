import AppKit
import DiveCore

/// End-to-end check of the synthetic-click visual feedback:
/// `InputController.execute(.click)` → `onClick` → `ScreenOverlay.clickEffect` →
/// real overlay window with a ripple at the click location. The click targets a
/// window owned by this process, so no external app is touched.
@MainActor
enum ClickEffectCheck {
    static func run(outDir: String) async -> Bool {
        let dir = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            print("CLICK_EFFECT FAILED no screen")
            return false
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height

        // Own test window placed on the main display (AppKit coordinates).
        let targetAppKit = NSRect(x: screen.frame.midX - 150, y: screen.frame.midY - 100, width: 300, height: 200)
        let probe = NSWindow(contentRect: targetAppKit, styleMask: [.borderless], backing: .buffered, defer: false)
        probe.isOpaque = true
        probe.backgroundColor = .darkGray
        probe.level = .floating
        probe.isReleasedWhenClosed = false
        probe.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(200))

        let quartzFrame = CGRect(
            x: targetAppKit.minX,
            y: primaryHeight - targetAppKit.maxY,
            width: targetAppKit.width,
            height: targetAppKit.height
        )

        let overlay = ScreenOverlay()
        let takeover = TakeoverMonitor()
        let input = InputController(takeover: takeover)
        var fired: CGPoint?
        input.onClick = { point in
            fired = point
            overlay.clickEffect(quartzPoint: point, style: .acting)
        }
        overlay.startRunningCursor()
        try? await Task.sleep(for: .milliseconds(120))

        let empty = AccessibilitySnapshot(windowRect: quartzFrame, elements: [])
        do {
            try await input.execute(
                .click(elementId: nil, x: 500, y: 500, label: "自检窗口"),
                snapshot: empty,
                windowFrame: quartzFrame,
                targetPID: 0
            )
        } catch {
            print("CLICK_EFFECT FAILED execute: \(error.localizedDescription)")
            overlay.hide()
            probe.close()
            return false
        }
        let expected = CGPoint(x: quartzFrame.midX, y: quartzFrame.midY)
        guard let fired else {
            print("CLICK_EFFECT FAILED onClick not called")
            overlay.hide()
            probe.close()
            return false
        }
        let delta = hypot(fired.x - expected.x, fired.y - expected.y)
        print("CLICK_EFFECT onClick point=\(Int(fired.x)),\(Int(fired.y)) expected=\(Int(expected.x)),\(Int(expected.y)) delta=\(String(format: "%.1f", delta))px")
        guard delta <= 2 else {
            print("CLICK_EFFECT FAILED click point mismatch")
            overlay.hide()
            probe.close()
            return false
        }

        try? await Task.sleep(for: .milliseconds(160))
        let myPID = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == myPID }
        var captured = 0
        var overlayCaptured = false
        for (idx, w) in mine.enumerated() {
            guard let number = w[kCGWindowNumber as String] as? Int,
                  let bounds = w[kCGWindowBounds as String] as? [String: Any] else { continue }
            let width = bounds["Width"] as? Double ?? 0
            let height = bounds["Height"] as? Double ?? 0
            let path = dir.appendingPathComponent("click-\(idx)-\(number).png").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-l", String(number), path]
            try? p.run()
            p.waitUntilExit()
            let ok = p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
            print("CLICK_EFFECT window id=\(number) size=\(Int(width))x\(Int(height)) path=\(path) captured=\(ok)")
            if ok {
                captured += 1
                if width >= screen.frame.width - 1 && height >= screen.frame.height - 1 {
                    overlayCaptured = true
                }
            }
        }
        overlay.hide()
        probe.close()
        let pass = captured > 0 && overlayCaptured
        print(pass ? "CLICK_EFFECT PASS" : "CLICK_EFFECT FAILED overlay window not captured")
        return pass
    }
}
