import AppKit
import Combine
import SwiftUI
import DiveCore

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: FloatingPanel?
    private var shortcut: PanelShortcut?
    private let overlay = ScreenOverlay()
    private let takeover = TakeoverMonitor()
    private lazy var session = SkyDiveSession(overlay: overlay, takeover: takeover)
    private var mcpHost: MCPBridgeHost?
    private var phoneWindow: PhoneWindowController?
    private var targetObserver: AnyCancellable?
    var testSession: SkyDiveSession { session }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = OhMyDiveBrand.appIconNSImage
        setupMainMenu()
        if Conversation.replayPath != nil {
            session.useComputerMemory = false
            setbuf(stdout, nil)
            session.voice.model.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 150) {
                print("Voice verification failed: timeout")
                NSApp.terminate(nil)
            }
            return
        }
        shortcut = PanelShortcut { [weak self] in
            Task { @MainActor in
                self?.toggleShortcut()
            }
        }
        session.shortcutRegistered = (shortcut != nil)

        takeover.setPanelFrameProvider { [weak self] in
            guard let frame = self?.panel?.frame else { return nil }
            let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900)
            let q = DisplayLayout.appKitToQuartz(
                rect: CropBox(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
                primaryHeight: primaryHeight
            )
            return CGRect(x: q.x, y: q.y, width: q.width, height: q.height)
        }

        let rootView = CommandPanel(session: session) { [weak self] newSize in
            self?.resizePanel(to: newSize)
        }
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []

        let floating = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 256),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        floating.isOpaque = false
        floating.backgroundColor = .clear
        floating.hasShadow = true
        floating.title = "OhMyDive"
        floating.titleVisibility = .hidden
        floating.isFloatingPanel = true
        floating.level = .floating
        floating.isReleasedWhenClosed = false
        floating.hidesOnDeactivate = false
        floating.isMovableByWindowBackground = true
        floating.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        floating.contentView = hosting
        floating.delegate = self

        self.panel = floating
        observeTarget()
        resizePanel(to: floating.frame.size)
        floating.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Preload local ASR + Jev voice models in the background right after the panel is visible
        // so opening voice input has zero model-load wait (skip only for non-voice --panel-selfcheck).
        let args = CommandLine.arguments
        let skipPreload = args.contains("--panel-selfcheck") && !args.contains("--voice")
        if !skipPreload {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.session.voice.preload()
            }
        }

        // Start local Streamable HTTP MCP server hosted inside OhMyDive.app so external agents
        // (WorkBuddy, Claude Code, Codex, OpenCode, etc.) inherit this signed app's TCC grants.
        let mcpDisabled = ProcessInfo.processInfo.environment["OHMYDIVE_MCP_DISABLE"] == "1"
        let isSelfCheck = args.contains("--panel-selfcheck")
        if !mcpDisabled && !isSelfCheck {
            let host = MCPBridgeHost(executor: LiveMCPExecutor(session: session))
            self.mcpHost = host
            Task {
                do {
                    let boundPort = try await host.start(writeStatusFile: true)
                    RunLogger.appendLine("MCP server ready at http://127.0.0.1:\(boundPort)/mcp")
                } catch {
                    RunLogger.appendLine("MCP server failed to start: \(error.localizedDescription)")
                }
            }
        }
    }

    /// The iPhone window comes and goes with what the tasks work on.
    private func observeTarget() {
        session.phone.onStopRequest = { [weak self] in
            self?.session.stop(reason: "已在 iPhone 窗口停止任务", expandPanel: true)
        }
        session.onFocusPhoneWindow = { [weak self] in
            guard let self else { return }
            self.phoneWindow?.bringToFront(beside: self.panel?.frame)
        }
        session.onFocusMainPanel = { [weak self] in
            guard let self, let panel = self.panel else { return }
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        targetObserver = session.$target.removeDuplicates().sink { [weak self] target in
            guard let self else { return }
            switch target {
            case .phone:
                let window = phoneWindow ?? PhoneWindowController(
                    phone: session.phone,
                    onClose: { [weak self] in self?.session.target = .mac },
                    onFocusPanel: { [weak self] in self?.session.focusMainPanel() },
                    onUseGuide: { [weak self] in self?.session.switchToPhoneGuide() }
                )
                phoneWindow = window
                window.show(beside: panel?.frame)
            case .mac:
                phoneWindow?.hide()
            }
        }
    }

    private func setupMainMenu() {
        let menu = NSMenu()
        let appMenu = NSMenu()
        menu.addItem(withTitle: "OhMyDive", action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "退出 OhMyDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editMenu = NSMenu(title: "编辑")
        menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = editMenu
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
    }

    private func screenUnderMouse() -> NSScreen? {
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(loc) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func resizePanel(to size: CGSize, on targetScreen: NSScreen? = nil) {
        guard let panel,
              let visible = (targetScreen ?? panel.screen ?? screenUnderMouse())?.visibleFrame else { return }
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 12
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()
    }

    private func toggleShortcut() {
        if session.isWorking {
            session.stop(reason: "通过快捷键 ⌥⇧Space 停止任务", expandPanel: true)
            if let panel {
                resizePanel(to: panel.frame.size, on: screenUnderMouse())
                panel.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if !session.compact && panel?.isKeyWindow == true {
            session.compact = true
        } else {
            session.expandCompactResult()
            session.warmupNetwork()
            if let panel {
                resizePanel(to: panel.frame.size, on: screenUnderMouse())
                panel.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        session.compact = false
        session.warmupNetwork()
        panel?.makeKeyAndOrderFront(nil)
        return true
    }

    func shutdownForCheck() {
        mcpHost?.stop(removeStatusFile: true)
        mcpHost = nil
        session.voice.model.shutdown()
        session.stop()
        session.phone.close()
        overlay.hide()
        takeover.stop()
        shortcut = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        mcpHost?.stop(removeStatusFile: true)
        mcpHost = nil
        session.voice.model.shutdown()
        session.stop()
        session.phone.close()
        overlay.hide()
        takeover.stop()
        shortcut = nil
    }

    func windowWillClose(_ notification: Notification) {
        if let w = notification.object as? NSWindow, w === panel {
            session.stop()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
