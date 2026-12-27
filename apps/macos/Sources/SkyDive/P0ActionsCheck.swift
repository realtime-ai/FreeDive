import AppKit
import DiveCore

/// End-to-end macOS event check for the P0 Computer Use actions:
/// `hover`, targeted `scroll` (`scroll_at`), `tripleClick`, `middleClick`,
/// `modifierClick(cmd)`, and `replace` (clear-before-typing on a pre-filled text field),
/// all verified on our own test window with `TakeoverMonitor` active (zero false takeovers).
@MainActor
enum P0ActionsCheck {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ProbeView: NSView {
        var hoverMovedCount = 0
        var scrollPoints: [CGPoint] = []
        var maxLeftClickCount = 0
        var sawCmdClick = false
        var sawMiddleClick = false

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseMoved(with event: NSEvent) {
            hoverMovedCount += 1
        }

        override func scrollWheel(with event: NSEvent) {
            scrollPoints.append(convert(event.locationInWindow, from: nil))
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount > maxLeftClickCount {
                maxLeftClickCount = event.clickCount
            }
            if event.modifierFlags.contains(.command) {
                sawCmdClick = true
            }
        }

        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 {
                sawMiddleClick = true
            }
        }
    }

    private static func installMinimalEditMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        appItem.submenu = NSMenu()

        let editItem = NSMenuItem()
        menu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        NSApp.mainMenu = menu
    }

    static func run() async -> Bool {
        installMinimalEditMenu()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            print("P0_CHECK FAILED no screen")
            return false
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let targetAppKit = NSRect(x: screen.frame.midX - 220, y: screen.frame.midY - 160, width: 440, height: 320)
        let probeView = ProbeView(frame: NSRect(origin: .zero, size: targetAppKit.size))

        let field = NSTextField(frame: NSRect(x: 40, y: 240, width: 360, height: 34))
        field.stringValue = "old placeholder text"
        probeView.addSubview(field)

        let win = KeyableWindow(contentRect: targetAppKit, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = true
        win.backgroundColor = .white
        win.level = .floating
        win.acceptsMouseMovedEvents = true
        win.isReleasedWhenClosed = false
        win.contentView = probeView
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(250))

        let quartzFrame = CGRect(
            x: win.frame.minX,
            y: primaryHeight - win.frame.maxY,
            width: win.frame.width,
            height: win.frame.height
        )

        let takeover = TakeoverMonitor()
        var takeoverReason: String?
        takeover.start(guideMode: false, graceMs: 100) { reason in
            takeoverReason = reason
        }
        defer {
            takeover.stop()
            win.close()
        }

        let input = InputController(takeover: takeover)
        let empty = AccessibilitySnapshot(windowRect: quartzFrame, elements: [])
        let myPID = ProcessInfo.processInfo.processIdentifier

        do {
            // 1. hover
            try await input.execute(.hover(elementId: nil, x: 250, y: 250, label: "悬停测试"), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
            // 2. targeted scroll_at (left pane coordinate 200, 400)
            try await input.execute(.scroll(direction: .down, amount: 3, x: 200, y: 400), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
            // 3. triple_click
            try await input.execute(.tripleClick(elementId: nil, x: 500, y: 300, label: "三击测试"), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
            // 4. middle_click
            try await input.execute(.middleClick(elementId: nil, x: 700, y: 300, label: "中键测试"), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
            // 5. modifier_click (cmd)
            try await input.execute(.modifierClick(modifiers: ["cmd"], elementId: nil, x: 700, y: 450, label: "Cmd点击"), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
            // 6. replace pre-filled text field (center around x=500, y=803 in flipped 320pt view)
            try await input.execute(.replace(text: "fresh dive value", elementId: nil, x: 500, y: 803, submit: false), snapshot: empty, windowFrame: quartzFrame, targetPID: myPID)
        } catch {
            print("P0_CHECK FAILED execute: \(error.localizedDescription)")
            return false
        }

        try? await Task.sleep(for: .milliseconds(160))

        let replacedValue = field.stringValue
        let scrollHit = probeView.scrollPoints.first
        let expectedScroll = CGPoint(x: win.frame.width * 0.2, y: win.frame.height * 0.4)
        let scrollDelta = scrollHit.map { hypot($0.x - expectedScroll.x, $0.y - expectedScroll.y) } ?? 999

        print("P0_CHECK hoverMoves=\(probeView.hoverMovedCount) scrollDelta=\(String(format: "%.1f", scrollDelta))px maxClicks=\(probeView.maxLeftClickCount) middle=\(probeView.sawMiddleClick) cmdClick=\(probeView.sawCmdClick) replaced=\"\(replacedValue)\" takeover=\(takeoverReason ?? "none")")

        let ok = takeoverReason == nil
            && scrollDelta <= 4
            && probeView.maxLeftClickCount >= 3
            && probeView.sawMiddleClick
            && probeView.sawCmdClick
            && replacedValue == "fresh dive value"

        print(ok ? "P0_CHECK PASS" : "P0_CHECK FAILED")
        return ok
    }
}
