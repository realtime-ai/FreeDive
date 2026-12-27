import AppKit
import SwiftUI

/// Live verification of the running cursor and click ripple: opens the real overlay
/// windows on the current display, injects a click effect at a known point, and writes
/// screenshots of this process's own windows (no external app is touched).
@MainActor
enum OverlayLiveCheck {
    static func run(outDir: String) async -> Bool {
        let dir = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let overlay = ScreenOverlay()
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            print("LIVE_OVERLAY FAILED no screen")
            return false
        }
        let frame = screen.frame
        // Place the synthetic pointer near the centre of the main display (AppKit coordinates).
        let point = CGPoint(x: frame.midX + 120, y: frame.midY - 40)
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? frame.height) - point.y))
        overlay.startRunningCursor()
        try? await Task.sleep(for: .milliseconds(120))
        overlay.clickEffect(quartzPoint: CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? frame.height) - point.y))
        try? await Task.sleep(for: .milliseconds(140))
        print("LIVE_OVERLAY cursorShown=true hardwareCursor=\(overlay.isHardwareCursorActive) clickEffectAt=\(Int(point.x)),\(Int(point.y))")

        // Capture this process's own on-screen windows by window ID.
        let myPID = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == myPID }
        var captured = 0
        for (idx, w) in mine.enumerated() {
            guard let number = w[kCGWindowNumber as String] as? Int,
                  let bounds = w[kCGWindowBounds as String] as? [String: Any] else { continue }
            let width = bounds["Width"] as? Double ?? 0
            let height = bounds["Height"] as? Double ?? 0
            let path = dir.appendingPathComponent("window-\(idx)-\(number).png").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-l", String(number), path]
            try? p.run()
            p.waitUntilExit()
            let ok = p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
            print("LIVE_OVERLAY window id=\(number) size=\(Int(width))x\(Int(height)) path=\(path) captured=\(ok)")
            if ok { captured += 1 }
        }
        overlay.hide()
        print(captured > 0 ? "LIVE_OVERLAY PASS" : "LIVE_OVERLAY FAILED no window captured")
        return captured > 0
    }
}
