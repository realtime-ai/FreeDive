import AppKit
import Combine
import SwiftUI
import DiveCore

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let savedAnchorDefaultsKey = "ohmydive.panel.anchor.v1"

    private var panel: FloatingPanel?
    private var shortcut: PanelShortcut?
    private let overlay = ScreenOverlay()
    private let takeover = TakeoverMonitor()
    private let dragController = PanelDragController()
    private lazy var session = SkyDiveSession(overlay: overlay, takeover: takeover)
    private var mcpHost: MCPBridgeHost?
    private var phoneWindow: PhoneWindowController?
    private var targetObserver: AnyCancellable?
    private var screenParametersObserver: NSObjectProtocol?

    private var savedAnchor: SavedPanelAnchor?
    private var programmaticFrameUpdateCount = 0
    private var isProgrammaticFrameUpdate: Bool { programmaticFrameUpdateCount > 0 }
    private var persistenceEnabled = true
    private var persistAnchorWorkItem: DispatchWorkItem?

    var testSession: SkyDiveSession { session }
    var testDragController: PanelDragController { dragController }
    var testHasSavedAnchor: Bool { savedAnchor != nil }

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

        let args = CommandLine.arguments
        let isSelfCheck = args.contains("--panel-selfcheck")
        persistenceEnabled = !isSelfCheck
        if persistenceEnabled {
            savedAnchor = loadSavedAnchor()
        }

        shortcut = PanelShortcut { [weak self] in
            Task { @MainActor in
                self?.toggleShortcut()
            }
        }
        session.shortcutRegistered = (shortcut != nil)

        takeover.setPanelFrameProvider { [weak self] in
            guard let self, let frame = self.panel?.frame else { return nil }
            let pad: CGFloat = self.dragController.isDragging ? 24 : 0
            let effective = frame.insetBy(dx: -pad, dy: -pad)
            let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900)
            let q = DisplayLayout.appKitToQuartz(
                rect: CropBox(x: effective.minX, y: effective.minY, width: effective.width, height: effective.height),
                primaryHeight: primaryHeight
            )
            return CGRect(x: q.x, y: q.y, width: q.width, height: q.height)
        }

        configureDragController()

        let rootView = CommandPanel(session: session, dragController: dragController) { [weak self] newSize in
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
        floating.frameConstrainer = { [weak self] proposed in
            guard let self, !self.isProgrammaticFrameUpdate, !self.dragController.isDragging else {
                return proposed
            }
            return self.clampLiveDragFrame(proposed, cursor: NSEvent.mouseLocation)
        }

        self.panel = floating
        observeTarget()
        observeScreenParameters()
        resizePanel(to: floating.frame.size)
        floating.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Preload local ASR + Jev voice models in the background right after the panel is visible
        // so opening voice input has zero model-load wait (skip only for non-voice --panel-selfcheck).
        let skipPreload = isSelfCheck && !args.contains("--voice")
        if !skipPreload {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.session.voice.preload()
            }
        }

        // Start local Streamable HTTP MCP server hosted inside OhMyDive.app so external agents
        // (WorkBuddy, Claude Code, Codex, OpenCode, etc.) inherit this signed app's TCC grants.
        let mcpDisabled = ProcessInfo.processInfo.environment["OHMYDIVE_MCP_DISABLE"] == "1"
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

    private func configureDragController() {
        dragController.isCompactProvider = { [weak self] in
            self?.session.compact ?? false
        }
        dragController.onLiveDragFrame = { [weak self] proposed, cursor in
            self?.clampLiveDragFrame(proposed, cursor: cursor) ?? proposed
        }
        dragController.onDragStateChanged = { [weak self] dragging in
            guard let self else { return }
            if self.session.compactResultVisible {
                self.session.setCompactResultHovering(dragging)
            }
        }
        dragController.onDragEnded = { [weak self] finalFrame, cursor in
            self?.finishUserDrag(finalFrame: finalFrame, cursor: cursor)
        }
        dragController.onResetPosition = { [weak self] in
            self?.resetPanelPosition(animated: true)
        }
        dragController.onToggleCompact = { [weak self] in
            guard let self else { return }
            if self.session.compact {
                self.session.expandCompactResult()
            } else {
                self.session.compact = true
            }
        }
    }

    private func observeScreenParameters() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let panel = self.panel else { return }
                self.resizePanel(to: panel.frame.size)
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

    private static func displayID(for screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private static func currentScreenAreas() -> [ScreenVisibleArea] {
        NSScreen.screens.map { screen in
            ScreenVisibleArea(
                displayID: displayID(for: screen),
                frame: panelRect(from: screen.frame),
                visibleFrame: panelRect(from: screen.visibleFrame)
            )
        }
    }

    private static func panelRect(from rect: NSRect) -> PanelRect {
        PanelRect(
            x: Double(rect.minX),
            y: Double(rect.minY),
            width: Double(rect.width),
            height: Double(rect.height)
        )
    }

    private static func nsRect(from rect: PanelRect) -> NSRect {
        NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    private func clampLiveDragFrame(_ proposed: NSRect, cursor: NSPoint) -> NSRect {
        let screens = Self.currentScreenAreas()
        guard !screens.isEmpty else { return proposed }
        let clamped = PanelPlacement.clampForLiveDrag(
            proposedFrame: Self.panelRect(from: proposed),
            screens: screens,
            cursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y))
        )
        return Self.nsRect(from: clamped)
    }

    private func finishUserDrag(finalFrame: NSRect, cursor: NSPoint) {
        guard let panel else { return }
        let screens = Self.currentScreenAreas()
        guard let settled = PanelPlacement.settleAfterDrag(
            frame: Self.panelRect(from: finalFrame),
            screens: screens,
            cursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y))
        ) else { return }

        let targetRect = Self.nsRect(from: settled.frame)
        if abs(targetRect.minX - panel.frame.minX) > 0.5 || abs(targetRect.minY - panel.frame.minY) > 0.5 {
            applyPanelFrame(targetRect, animated: false)
        } else {
            panel.invalidateShadow()
        }

        savedAnchor = PanelPlacement.makeAnchor(for: settled.frame, on: settled.screen)
        persistSavedAnchorNow()
    }

    func resetPanelPosition(animated: Bool = false) {
        savedAnchor = nil
        clearPersistedAnchor()
        guard let panel else { return }
        resizePanel(to: panel.frame.size, on: panel.screen ?? screenUnderMouse(), animated: animated)
    }

    private func applyPanelFrame(_ rect: NSRect, animated: Bool) {
        guard let panel else { return }
        if animated {
            programmaticFrameUpdateCount += 1
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(rect, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.programmaticFrameUpdateCount = max(0, self.programmaticFrameUpdateCount - 1)
                    self.panel?.invalidateShadow()
                }
            })
        } else {
            programmaticFrameUpdateCount += 1
            panel.setFrame(rect, display: true)
            programmaticFrameUpdateCount = max(0, programmaticFrameUpdateCount - 1)
            panel.invalidateShadow()
        }
    }

    private func resizePanel(to size: CGSize, on targetScreen: NSScreen? = nil, animated: Bool = false) {
        guard let panel else { return }
        let screens = Self.currentScreenAreas()
        guard !screens.isEmpty else { return }

        let preferredID = targetScreen.map(Self.displayID(for:))
        let fallbackID = (panel.screen ?? screenUnderMouse()).map(Self.displayID(for:))
        let resolved = PanelPlacement.resolveFrame(
            size: PanelSize(width: Double(size.width), height: Double(size.height)),
            anchor: savedAnchor,
            screens: screens,
            preferredDisplayID: preferredID,
            fallbackDisplayID: fallbackID
        )

        // When explicitly summoned onto another monitor via shortcut, adopt that display
        // so subsequent resizes remain on the monitor the user is looking at.
        if let preferredID,
           let anchor = savedAnchor,
           preferredID != anchor.displayID,
           let newScreen = screens.first(where: { $0.displayID == resolved.resolvedDisplayID }) {
            savedAnchor = PanelPlacement.makeAnchor(for: resolved.frame, on: newScreen)
            persistSavedAnchorNow()
        }

        applyPanelFrame(Self.nsRect(from: resolved.frame), animated: animated)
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

    // MARK: - Anchor Persistence

    private func loadSavedAnchor() -> SavedPanelAnchor? {
        guard let data = UserDefaults.standard.data(forKey: Self.savedAnchorDefaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(SavedPanelAnchor.self, from: data)
    }

    private func persistSavedAnchorNow() {
        persistAnchorWorkItem?.cancel()
        persistAnchorWorkItem = nil
        guard persistenceEnabled else { return }
        guard let savedAnchor else {
            UserDefaults.standard.removeObject(forKey: Self.savedAnchorDefaultsKey)
            return
        }
        if let data = try? JSONEncoder().encode(savedAnchor) {
            UserDefaults.standard.set(data, forKey: Self.savedAnchorDefaultsKey)
        }
    }

    private func schedulePersistSavedAnchor() {
        guard persistenceEnabled else { return }
        persistAnchorWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.persistSavedAnchorNow()
            }
        }
        persistAnchorWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func clearPersistedAnchor() {
        persistAnchorWorkItem?.cancel()
        persistAnchorWorkItem = nil
        guard persistenceEnabled else { return }
        UserDefaults.standard.removeObject(forKey: Self.savedAnchorDefaultsKey)
    }

    // MARK: - NSApplicationDelegate & NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard let moved = notification.object as? NSWindow,
              moved === panel,
              !isProgrammaticFrameUpdate,
              !dragController.isDragging else { return }
        let screens = Self.currentScreenAreas()
        let frame = Self.panelRect(from: moved.frame)
        let cursor = NSEvent.mouseLocation
        guard let screen = PanelPlacement.screenContainingMost(
            of: frame,
            in: screens,
            fallbackCursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y))
        ) else { return }
        savedAnchor = PanelPlacement.makeAnchor(for: frame, on: screen)
        schedulePersistSavedAnchor()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        session.compact = false
        session.warmupNetwork()
        panel?.makeKeyAndOrderFront(nil)
        return true
    }

    private func cleanupResources() {
        persistAnchorWorkItem?.cancel()
        persistAnchorWorkItem = nil
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        mcpHost?.stop(removeStatusFile: true)
        mcpHost = nil
        session.voice.model.shutdown()
        session.stop()
        session.phone.close()
        overlay.hide()
        takeover.stop()
        shortcut = nil
    }

    func shutdownForCheck() {
        cleanupResources()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupResources()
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
