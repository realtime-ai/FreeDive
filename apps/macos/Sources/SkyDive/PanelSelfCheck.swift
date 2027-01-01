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
    private static func click(_ window: NSWindow, topX: CGFloat, topY: CGFloat, clickCount: Int = 1) {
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
                clickCount: clickCount,
                pressure: type == .leftMouseDown ? 1 : 0
            ) else { continue }
            window.sendEvent(ev)
        }
    }

    /// Sends a synthetic mouse drag starting at top-left window coordinates `(topX, topY)` by AppKit delta `(dx, dy)`.
    private static func drag(
        _ window: NSWindow,
        topX: CGFloat,
        topY: CGFloat,
        dx: CGFloat,
        dy: CGFloat,
        setCursor: (NSPoint) -> Void
    ) {
        let startLocal = NSPoint(x: topX, y: window.frame.height - topY)
        let startScreen = NSPoint(x: window.frame.minX + startLocal.x, y: window.frame.minY + startLocal.y)
        setCursor(startScreen)

        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startLocal,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        ) {
            window.sendEvent(down)
        }

        let steps = 4
        for step in 1...steps {
            let frac = CGFloat(step) / CGFloat(steps)
            let curScreen = NSPoint(x: startScreen.x + dx * frac, y: startScreen.y + dy * frac)
            setCursor(curScreen)
            let local = NSPoint(x: curScreen.x - window.frame.minX, y: curScreen.y - window.frame.minY)
            if let moved = NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: local,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 10 + step,
                clickCount: 1,
                pressure: 1
            ) {
                window.sendEvent(moved)
            }
        }

        let endScreen = NSPoint(x: startScreen.x + dx, y: startScreen.y + dy)
        setCursor(endScreen)
        let endLocal = NSPoint(x: endScreen.x - window.frame.minX, y: endScreen.y - window.frame.minY)
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: endLocal,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 20,
            clickCount: 1,
            pressure: 0
        ) {
            window.sendEvent(up)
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

        // Route synthetic screen cursor through PanelDragController for drag tests.
        var syntheticCursor = NSPoint.zero
        let originalProvider = controller.testDragController.screenPointProvider
        controller.testDragController.screenPointProvider = { _, _ in syntheticCursor }
        defer { controller.testDragController.screenPointProvider = originalProvider }

        // 1. Expanded panel header drag moves window and persists across collapse/expand/settings.
        guard let initialPanel = panelWindow() else { print("PANEL_CHECK FAILED: panel gone"); return false }
        let defaultFrame = initialPanel.frame
        drag(initialPanel, topX: 110, topY: 32, dx: -90, dy: -70) { syntheticCursor = $0 }
        try? await Task.sleep(for: .milliseconds(120))
        let draggedFrame = initialPanel.frame
        guard abs(draggedFrame.minX - (defaultFrame.minX - 90)) < 4,
              abs(draggedFrame.minY - (defaultFrame.minY - 70)) < 4,
              controller.testHasSavedAnchor else {
            print("PANEL_CHECK FAILED: expanded header drag expected dx=-90 dy=-70, got \(defaultFrame) -> \(draggedFrame)")
            return false
        }
        print("PANEL_CHECK expanded drag OK (\(Int(draggedFrame.minX)), \(Int(draggedFrame.minY)))")

        // 2. 收起 → compact island stays anchored at dragged top-center (NOT snapped back to screen center).
        let (cx, cy) = headerButton(initialPanel, slotFromRight: 0)
        click(initialPanel, topX: cx, topY: cy)
        guard await waitFor(2, { session.compact ? true : nil }) != nil else {
            print("PANEL_CHECK FAILED: 收起 (compact=false)")
            return false
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard let island = panelWindow() else { print("PANEL_CHECK FAILED: island gone"); return false }
        let islandFrameAfterCollapse = island.frame
        guard abs(islandFrameAfterCollapse.midX - draggedFrame.midX) < 4,
              abs(islandFrameAfterCollapse.maxY - draggedFrame.maxY) < 4 else {
            print("PANEL_CHECK FAILED: compact island snapped away from dragged anchor: expected midX=\(draggedFrame.midX) maxY=\(draggedFrame.maxY), got \(islandFrameAfterCollapse)")
            return false
        }

        // 3. Drag compact island directly: moves window WITHOUT expanding!
        drag(island, topX: 120, topY: 22, dx: 140, dy: -45) { syntheticCursor = $0 }
        try? await Task.sleep(for: .milliseconds(150))
        let islandAfterDrag = island.frame
        guard session.compact,
              abs(islandAfterDrag.minX - (islandFrameAfterCollapse.minX + 140)) < 4,
              abs(islandAfterDrag.minY - (islandFrameAfterCollapse.minY - 45)) < 4 else {
            print("PANEL_CHECK FAILED: compact island drag failed (compact=\(session.compact) frame=\(islandAfterDrag))")
            return false
        }
        print("PANEL_CHECK compact island drag OK (\(Int(islandAfterDrag.minX)), \(Int(islandAfterDrag.minY)))")

        // 4. Short click on compact island → expands cleanly at the new dragged anchor.
        let clickPoint = NSPoint(x: islandAfterDrag.minX + 120, y: islandAfterDrag.minY + (islandAfterDrag.height - 22))
        syntheticCursor = clickPoint
        click(island, topX: 120, topY: 22)
        guard await waitFor(2, { session.compact ? nil : true }) != nil else {
            print("PANEL_CHECK FAILED: 展开 SkyDive (compact still true)")
            return false
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard let expanded = panelWindow() else { print("PANEL_CHECK FAILED: expanded gone"); return false }
        guard abs(expanded.frame.midX - islandAfterDrag.midX) < 4,
              abs(expanded.frame.maxY - islandAfterDrag.maxY) < 4 else {
            print("PANEL_CHECK FAILED: expanded panel jumped away from compact drag anchor: expected midX=\(islandAfterDrag.midX) maxY=\(islandAfterDrag.maxY), got \(expanded.frame)")
            return false
        }
        print("PANEL_CHECK compact/expand at dragged anchor OK")

        // 5. 设置 → open & close preserves custom dragged top-center.
        let (sx, sy) = headerButton(expanded, slotFromRight: 1)
        click(expanded, topX: sx, topY: sy)
        guard await waitFor(2, { session.showSettings ? true : nil }) != nil else {
            print("PANEL_CHECK FAILED: 设置 open")
            return false
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard let settingsWin = panelWindow() else { print("PANEL_CHECK FAILED: settings win gone"); return false }
        let (sx2, sy2) = headerButton(settingsWin, slotFromRight: 1)
        click(settingsWin, topX: sx2, topY: sy2)
        guard await waitFor(2, { session.showSettings ? nil : true }) != nil else {
            print("PANEL_CHECK FAILED: 设置 close")
            return false
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard let afterSettings = panelWindow() else { print("PANEL_CHECK FAILED: panel gone after settings"); return false }
        guard abs(afterSettings.frame.midX - islandAfterDrag.midX) < 4,
              abs(afterSettings.frame.maxY - islandAfterDrag.maxY) < 4 else {
            print("PANEL_CHECK FAILED: settings close shifted anchor: \(afterSettings.frame)")
            return false
        }
        print("PANEL_CHECK settings toggle + anchor preservation OK")

        // 6. Double-click header resets back to default top-center.
        let headerCenterScreen = NSPoint(x: afterSettings.frame.minX + 110, y: afterSettings.frame.minY + (afterSettings.frame.height - 32))
        syntheticCursor = headerCenterScreen
        click(afterSettings, topX: 110, topY: 32, clickCount: 1)
        click(afterSettings, topX: 110, topY: 32, clickCount: 2)
        try? await Task.sleep(for: .milliseconds(350))
        guard !controller.testHasSavedAnchor,
              abs(afterSettings.frame.minX - defaultFrame.minX) < 4,
              abs(afterSettings.frame.minY - defaultFrame.minY) < 4 else {
            print("PANEL_CHECK FAILED: double-click header reset failed (hasAnchor=\(controller.testHasSavedAnchor) frame=\(afterSettings.frame) default=\(defaultFrame))")
            return false
        }
        print("PANEL_CHECK header double-click reset OK")

        if voice {
            // 7. Voice quick-call from the composer starts the local engine without opening the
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
            // 8. Confirm standalone voice console window is removed (single composer entry only).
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
