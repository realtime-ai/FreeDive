import AppKit
import AVFoundation

/// In-process UI check of the floating panel and voice console.
/// Drives the real SwiftUI panel with synthetic NSEvents delivered straight to the
/// panel window (`window.sendEvent`), so it works even when the screen is locked
/// (external Accessibility scripting is unavailable then).
@MainActor
enum PanelSelfCheck {
    private static func panelWindow() -> NSWindow? {
        NSApp.windows.first { $0.title == "OhMyDive" && $0.isVisible }
    }

    private static func waitFor<T>(_ timeout: Double, _ condition: @escaping () -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let hit = condition() { return hit }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return condition()
    }

    /// Sends a left click at a point given in top-left window coordinates.
    private static func click(_ window: NSWindow, topX: CGFloat, topY: CGFloat) {
        let point = NSPoint(x: topX, y: window.frame.height - topY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let ev = NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ) else { continue }
            window.sendEvent(ev)
        }
    }

    /// Top-right header button center: trailing padding 22, button 30 wide, header top padding 18 + 15.
    private static func headerButton(_ window: NSWindow, slotFromRight: CGFloat) -> (CGFloat, CGFloat) {
        (window.frame.width - 22 - 15 - slotFromRight * 40, 18 + 15)
    }

    static func run(voice: Bool) async -> Bool {
        guard await waitFor(6, { panelWindow() }) != nil else {
            print("PANEL_CHECK FAILED: panel window not found")
            return false
        }
        guard let controller = NSApp.delegate as? AppController else {
            print("PANEL_CHECK FAILED: no controller")
            return false
        }
        let session = controller.testSession
        try? await Task.sleep(for: .milliseconds(400))

        // 1. 收起 → compact island, 展开 → full panel.
        guard let panel = panelWindow() else { print("PANEL_CHECK FAILED: panel gone"); return false }
        let (cx, cy) = headerButton(panel, slotFromRight: 0)
        click(panel, topX: cx, topY: cy)
        guard await waitFor(2, { session.compact ? true : nil }) != nil else {
            print("PANEL_CHECK FAILED: 收起 (compact=false)")
            return false
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard let island = panelWindow() else { print("PANEL_CHECK FAILED: island gone"); return false }
        click(island, topX: 120, topY: 22)
        guard await waitFor(2, { session.compact ? nil : true }) != nil else {
            print("PANEL_CHECK FAILED: 展开 SkyDive (compact still true)")
            return false
        }
        print("PANEL_CHECK compact/expand OK")

        // 2. 设置 → open, again → close.
        try? await Task.sleep(for: .milliseconds(250))
        guard let expanded = panelWindow() else { print("PANEL_CHECK FAILED: expanded gone"); return false }
        let (sx, sy) = headerButton(expanded, slotFromRight: 1)
        click(expanded, topX: sx, topY: sy)
        guard await waitFor(2, { session.showSettings ? true : nil }) != nil else {
            print("PANEL_CHECK FAILED: 设置 open")
            return false
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard let settingsWin = panelWindow() else { print("PANEL_CHECK FAILED: settings win gone"); return false }
        click(settingsWin, topX: sx, topY: sy)
        guard await waitFor(2, { session.showSettings ? nil : true }) != nil else {
            print("PANEL_CHECK FAILED: 设置 close")
            return false
        }
        print("PANEL_CHECK settings toggle OK")

        if voice {
            // 3. Voice quick-call from the composer starts the local engine without opening the
            // microphone unless macOS has already granted it (locked screens cannot show prompts).
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            print("PANEL_CHECK microphone authorization=\(auth.rawValue) (authorized=3)")
            session.voice.quickCall()
            let ready = await waitFor(90, { () -> String? in
                if session.voice.model.failure != nil { return "failed" }
                if session.voice.model.ready { return "ready" }
                return nil
            })
            if ready == "failed" {
                print("PANEL_CHECK FAILED: 语音引擎启动失败 \(session.voice.model.failure ?? "")")
                return false
            }
            guard ready == "ready" else { print("PANEL_CHECK FAILED: voice not ready"); return false }
            print("PANEL_CHECK voice engine ready via quick-call")
            if auth == .authorized {
                guard await waitFor(20, { session.voice.model.calling ? true : nil }) != nil else {
                    print("PANEL_CHECK FAILED: call not started")
                    return false
                }
                guard await waitFor(3, { session.inCall ? true : nil }) != nil else {
                    print("PANEL_CHECK FAILED: inCall not set")
                    return false
                }
                try? await Task.sleep(for: .milliseconds(400))
                print("PANEL_CHECK voice quick-call OK (calling=true, inCall=true)")
                session.voice.quickCall()
                guard await waitFor(3, { session.voice.model.calling ? nil : true }) != nil else {
                    print("PANEL_CHECK FAILED: call did not end")
                    return false
                }
                print("PANEL_CHECK call ended OK")
            }
            // 4. Confirm standalone voice console window is removed (single composer entry only).
            if NSApp.windows.contains(where: { $0.title == "OhMyDive · 双工语音" }) {
                print("PANEL_CHECK FAILED: standalone voice console window should not exist")
                return false
            }
            print("PANEL_CHECK single voice entry OK")
        }
        print("PANEL_CHECK PASS")
        return true
    }
}
