import AppKit
import Combine
import SwiftUI
import DiveCore

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let savedAnchorDefaultsKey = "ohmydive.panel.anchor.v1"
    private static let savedNotchDockDefaultsKey = "ohmydive.panel.notchDock.v1"

    private var panel: FloatingPanel?
    private var shortcut: PanelShortcut?
    private let overlay = ScreenOverlay()
    private let takeover = TakeoverMonitor()
    private let dragController = PanelDragController()
    private let notchOverlay = NotchDockOverlayController()
    private lazy var session = SkyDiveSession(overlay: overlay, takeover: takeover)
    private var mcpHost: MCPBridgeHost?
    private var phoneWindow: PhoneWindowController?
    private var targetObserver: AnyCancellable?
    private var sessionDockCancellables: Set<AnyCancellable> = []
    private var screenParametersObserver: NSObjectProtocol?
    private var appResignActiveObserver: NSObjectProtocol?
    private var appBecomeActiveObserver: NSObjectProtocol?

    private var savedAnchor: SavedPanelAnchor?
    private var desiredPanelSize = CGSize(width: 560, height: 336)
    private var programmaticFrameUpdateCount = 0
    private var isProgrammaticFrameUpdate: Bool { programmaticFrameUpdateCount > 0 }
    private var persistenceEnabled = true
    private var persistAnchorWorkItem: DispatchWorkItem?

    // Notch / Dynamic Island auto-hide state
    private var notchMachine = NotchHoverMachine()
    private var notchDropCandidateDisplayID: UInt32?
    private var notchAnimationToken: UInt64 = 0
    private var notchMouseGlobalMonitor: Any?
    private var notchMouseLocalMonitor: Any?
    private var notchPollTimer: Timer?
    private var notchRevealWorkItem: DispatchWorkItem?
    private var notchHideWorkItem: DispatchWorkItem?

    // Background-window drag tracking (`isMovableByWindowBackground`)
    private var isBackgroundDragging = false
    private var backgroundDragProposedFrame: NSRect?
    private var backgroundDragReleaseTimer: Timer?

    var testSession: SkyDiveSession { session }
    var testDragController: PanelDragController { dragController }
    var testHasSavedAnchor: Bool { savedAnchor != nil }
    var testIsNotchDocked: Bool { notchMachine.mode.isDocked }
    var testIsNotchHidden: Bool { notchMachine.mode.isHidden }
    var testIsNotchRevealed: Bool { notchMachine.mode.isRevealed }
    /// Optional synthetic clock & cursor overrides used by `PanelSelfCheck`.
    var testNotchCursorProvider: (() -> NSPoint)?
    var testNotchNowProvider: (() -> Double)?
    var testNotchSuppressAutoPoll = false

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
        var restoredNotchDock: NotchDockConfig?
        if persistenceEnabled {
            savedAnchor = loadSavedAnchor()
            restoredNotchDock = loadSavedNotchDock()
        }

        shortcut = PanelShortcut { [weak self] in
            Task { @MainActor in
                self?.toggleShortcut()
            }
        }
        session.shortcutRegistered = (shortcut != nil)

        takeover.setPanelFrameProvider { [weak self] in
            guard let self,
                  let panel = self.panel,
                  !self.notchMachine.mode.isHidden,
                  panel.isVisible else { return nil }
            let frame = panel.frame
            let pad: CGFloat = (self.dragController.isDragging || self.isBackgroundDragging) ? 24 : 0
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
            let cursor = NSEvent.mouseLocation
            if (NSEvent.pressedMouseButtons & 1) != 0 {
                self.trackBackgroundDrag(proposed: proposed, cursor: cursor)
            }
            return self.clampLiveDragFrame(proposed, cursor: cursor)
        }

        self.panel = floating
        if let restoredNotchDock,
           let dockScreen = NotchDockPolicy.resolveDockedScreen(
               dockDisplayID: restoredNotchDock.displayID,
               in: Self.currentScreenAreas(),
               fallbackDisplayID: screenUnderMouse().map(Self.displayID(for:))
           ) {
            notchMachine.dockRevealed(on: dockScreen)
            dragController.isNotchDocked = true
            startNotchMonitoring()
        }
        observeTarget()
        observeSessionForNotchDock()
        observeScreenParameters()
        observeAppActivation()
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
            if dragging {
                self.cancelPendingNotchHide()
            }
        }
        dragController.onDragCancelled = { [weak self] in
            self?.clearNotchDropPreview()
        }
        dragController.onDragEnded = { [weak self] finalFrame, proposedFrame, cursor in
            self?.finishUserDrag(finalFrame: finalFrame, proposedFrame: proposedFrame, cursor: cursor)
        }
        dragController.onResetPosition = { [weak self] in
            self?.resetPanelPosition(animated: true)
        }
        dragController.onToggleCompact = { [weak self] in
            guard let self else { return }
            if self.session.compact {
                self.session.expandCompactResult()
                if self.notchMachine.mode.isHidden {
                    self.revealFromNotch(activate: true, animated: true)
                } else {
                    self.panel?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
            } else {
                self.session.compact = true
            }
        }
        dragController.onDockToNotch = { [weak self] in
            self?.dockCurrentScreenToNotch(animated: true)
        }
        dragController.onUndockFromNotch = { [weak self] in
            self?.undockFromNotch(reposition: true, animated: true)
        }
    }

    private func observeScreenParameters() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.handleScreenParametersChanged()
            }
        }
    }

    private func observeAppActivation() {
        appResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateNotchHover()
            }
        }
        appBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateNotchHover()
            }
        }
    }

    private func observeSessionForNotchDock() {
        session.$state
            .map(\.phase)
            .removeDuplicates()
            .sink { [weak self] phase in
                guard let self else { return }
                if self.notchMachine.mode.isHidden && (phase == .confirming || phase == .guiding) {
                    self.revealFromNotch(activate: true, animated: true)
                } else {
                    self.refreshNotchOverlayForCurrentState()
                    if self.notchMachine.mode.isRevealed {
                        self.evaluateNotchHover()
                    }
                }
            }
            .store(in: &sessionDockCancellables)

        session.$compactResultVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                guard let self else { return }
                if visible && self.notchMachine.mode.isHidden {
                    self.revealFromNotch(activate: false, animated: true)
                } else if !visible && self.notchMachine.mode.isRevealed {
                    self.evaluateNotchHover()
                }
            }
            .store(in: &sessionDockCancellables)

        session.$compact
            .removeDuplicates()
            .sink { [weak self] folded in
                guard let self else { return }
                if !folded && self.notchMachine.mode.isHidden {
                    self.revealFromNotch(activate: true, animated: true)
                } else if self.notchMachine.mode.isRevealed {
                    self.evaluateNotchHover()
                }
            }
            .store(in: &sessionDockCancellables)

        session.$showSettings
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.evaluateNotchHover()
            }
            .store(in: &sessionDockCancellables)

        Publishers.CombineLatest(session.$voiceActive.removeDuplicates(), session.$inCall.removeDuplicates())
            .sink { [weak self] _, _ in
                self?.refreshNotchOverlayForCurrentState()
            }
            .store(in: &sessionDockCancellables)
    }

    private func handleScreenParametersChanged() {
        if let dockID = notchMachine.mode.displayID {
            let screens = Self.currentScreenAreas()
            if let resolved = NotchDockPolicy.resolveDockedScreen(
                dockDisplayID: dockID,
                in: screens,
                fallbackDisplayID: screenUnderMouse().map(Self.displayID(for:))
            ) {
                if resolved.displayID != dockID {
                    if notchMachine.mode.isHidden {
                        notchMachine.dockAndHide(on: resolved, cursor: nil)
                    } else {
                        notchMachine.dockRevealed(on: resolved)
                    }
                    persistNotchDockConfig(NotchDockConfig(displayID: resolved.displayID))
                }
                if notchMachine.mode.isHidden {
                    refreshNotchOverlayForCurrentState()
                    return
                }
            }
        }
        if let panel {
            resizePanel(to: desiredPanelSize, on: nil, animated: false)
            _ = panel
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
            if self.notchMachine.mode.isHidden {
                self.revealFromNotch(activate: true, animated: true)
            } else {
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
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
            let notch: PanelRect? = {
                guard screen.safeAreaInsets.top > 0,
                      let left = screen.auxiliaryTopLeftArea,
                      let right = screen.auxiliaryTopRightArea,
                      right.minX > left.maxX + 20 else { return nil }
                return PanelRect(
                    x: Double(left.maxX),
                    y: Double(screen.frame.maxY - screen.safeAreaInsets.top),
                    width: Double(right.minX - left.maxX),
                    height: Double(screen.safeAreaInsets.top)
                )
            }()
            return ScreenVisibleArea(
                displayID: displayID(for: screen),
                frame: panelRect(from: screen.frame),
                visibleFrame: panelRect(from: screen.visibleFrame),
                notchRect: notch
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
        let proposedRect = Self.panelRect(from: proposed)
        let cursorPoint = PanelPoint(x: Double(cursor.x), y: Double(cursor.y))
        let dropScreen = NotchDockPolicy.dropTargetScreen(
            proposedFrame: proposedRect,
            cursor: cursorPoint,
            in: screens
        )
        updateNotchDropPreview(targetScreen: dropScreen)
        let clamped = PanelPlacement.clampForLiveDrag(
            proposedFrame: proposedRect,
            screens: screens,
            cursor: cursorPoint,
            allowTopNotchFlush: dropScreen != nil
        )
        return Self.nsRect(from: clamped)
    }

    private func trackBackgroundDrag(proposed: NSRect, cursor: NSPoint) {
        isBackgroundDragging = true
        backgroundDragProposedFrame = proposed
        cancelPendingNotchHide()
        guard backgroundDragReleaseTimer == nil else { return }
        backgroundDragReleaseTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }
                self.finishBackgroundDragIfNeeded()
            }
        }
    }

    private func finishBackgroundDragIfNeeded() {
        backgroundDragReleaseTimer?.invalidate()
        backgroundDragReleaseTimer = nil
        guard isBackgroundDragging else { return }
        isBackgroundDragging = false
        let lastProposed = backgroundDragProposedFrame
        backgroundDragProposedFrame = nil
        guard let panel else { return }
        finishUserDrag(
            finalFrame: panel.frame,
            proposedFrame: lastProposed ?? panel.frame,
            cursor: NSEvent.mouseLocation
        )
    }

    private func updateNotchDropPreview(targetScreen: ScreenVisibleArea?) {
        let newID = targetScreen?.displayID
        guard newID != notchDropCandidateDisplayID else { return }
        notchDropCandidateDisplayID = newID
        dragController.isHoveringNotchDrop = (targetScreen != nil)

        if let targetScreen {
            notchOverlay.showDropHint(on: targetScreen)
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            animatePanelAlpha(0.78, duration: 0.12)
        } else {
            notchOverlay.hide()
            animatePanelAlpha(1.0, duration: 0.12)
        }
    }

    private func clearNotchDropPreview() {
        guard notchDropCandidateDisplayID != nil || dragController.isHoveringNotchDrop else { return }
        notchDropCandidateDisplayID = nil
        dragController.isHoveringNotchDrop = false
        if !notchMachine.mode.isHidden {
            notchOverlay.hide()
            animatePanelAlpha(1.0, duration: 0.12)
        }
    }

    private func animatePanelAlpha(_ alpha: CGFloat, duration: TimeInterval) {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = alpha
        }
    }

    private func finishUserDrag(finalFrame: NSRect, proposedFrame: NSRect, cursor: NSPoint) {
        guard let panel else { return }
        let screens = Self.currentScreenAreas()
        let proposedRect = Self.panelRect(from: proposedFrame)
        let cursorPoint = PanelPoint(x: Double(cursor.x), y: Double(cursor.y))

        notchDropCandidateDisplayID = nil
        dragController.isHoveringNotchDrop = false

        if let dockScreen = NotchDockPolicy.dropTargetScreen(
            proposedFrame: proposedRect,
            cursor: cursorPoint,
            in: screens
        ) {
            dockAndHideIntoNotch(on: dockScreen, cursor: cursorPoint, animated: true)
            return
        }

        // Dropped away from the notch: ensure free-floating state and full opacity.
        if notchMachine.mode.isDocked {
            undockFromNotch(reposition: false, animated: false)
        } else {
            notchOverlay.hide()
            panel.alphaValue = 1.0
        }

        guard let settled = PanelPlacement.settleAfterDrag(
            frame: Self.panelRect(from: finalFrame),
            screens: screens,
            cursor: cursorPoint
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
        if notchMachine.mode.isDocked {
            undockFromNotch(reposition: false, animated: false)
        }
        savedAnchor = nil
        clearPersistedAnchor()
        guard let panel else { return }
        panel.alphaValue = 1.0
        if !panel.isVisible {
            panel.orderFront(nil)
        }
        resizePanel(to: desiredPanelSize, on: panel.screen ?? screenUnderMouse(), animated: animated)
    }

    // MARK: - Notch / Dynamic Island Auto-Hide

    private func dockCurrentScreenToNotch(animated: Bool) {
        let screens = Self.currentScreenAreas()
        let activeScreen = (panel?.screen ?? screenUnderMouse())
            .flatMap { ns in screens.first { $0.displayID == Self.displayID(for: ns) } }
            ?? screens.first
        guard let activeScreen else { return }
        let cursor = currentNotchCursor()
        dockAndHideIntoNotch(
            on: activeScreen,
            cursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y)),
            animated: animated
        )
    }

    private func dockAndHideIntoNotch(on screen: ScreenVisibleArea, cursor: PanelPoint?, animated: Bool) {
        cancelPendingNotchTimers()
        notchAnimationToken &+= 1
        let token = notchAnimationToken

        notchMachine.dockAndHide(on: screen, cursor: cursor)
        dragController.isNotchDocked = true
        persistNotchDockConfig(NotchDockConfig(displayID: screen.displayID))
        startNotchMonitoring()
        notchOverlay.hide()

        animateTuckIntoNotch(on: screen, token: token, animated: animated)
    }

    private func animateTuckIntoNotch(on screen: ScreenVisibleArea, token: UInt64, animated: Bool) {
        guard let panel else { return }
        let tuckSize = PanelSize(width: Double(desiredPanelSize.width), height: Double(desiredPanelSize.height))
        let tuckRect = Self.nsRect(from: NotchDockPolicy.hiddenTuckFrame(size: tuckSize, on: screen))

        let finishHide: @MainActor () -> Void = { [weak self] in
            guard let self,
                  token == self.notchAnimationToken,
                  self.notchMachine.mode.isHidden else { return }
            self.panel?.orderOut(nil)
            self.panel?.alphaValue = 1.0
            self.refreshNotchOverlayForCurrentState()
        }

        guard animated, panel.isVisible else {
            programmaticFrameUpdateCount += 1
            panel.setFrame(tuckRect, display: false)
            programmaticFrameUpdateCount = max(0, programmaticFrameUpdateCount - 1)
            finishHide()
            return
        }

        programmaticFrameUpdateCount += 1
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(tuckRect, display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.programmaticFrameUpdateCount = max(0, self.programmaticFrameUpdateCount - 1)
                finishHide()
            }
        })
    }

    private func revealFromNotch(on explicitScreen: ScreenVisibleArea? = nil, activate: Bool, animated: Bool) {
        guard let panel else { return }
        let screens = Self.currentScreenAreas()
        guard let screen = explicitScreen
            ?? notchMachine.mode.displayID.flatMap({
                NotchDockPolicy.resolveDockedScreen(
                    dockDisplayID: $0,
                    in: screens,
                    fallbackDisplayID: screenUnderMouse().map(Self.displayID(for:))
                )
            })
            ?? screens.first else { return }

        cancelPendingNotchTimers()
        notchAnimationToken &+= 1
        let token = notchAnimationToken

        notchMachine.dockRevealed(on: screen)
        dragController.isNotchDocked = true
        notchOverlay.hide()

        let size = PanelSize(width: Double(desiredPanelSize.width), height: Double(desiredPanelSize.height))
        let targetRect = Self.nsRect(from: NotchDockPolicy.revealedFrame(size: size, on: screen))
        let startRect = Self.nsRect(from: NotchDockPolicy.hiddenTuckFrame(size: size, on: screen))

        if !panel.isVisible {
            programmaticFrameUpdateCount += 1
            panel.setFrame(animated ? startRect : targetRect, display: false)
            panel.alphaValue = animated ? 0.0 : 1.0
            programmaticFrameUpdateCount = max(0, programmaticFrameUpdateCount - 1)

            if activate {
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                panel.orderFront(nil)
            }

            if animated {
                programmaticFrameUpdateCount += 1
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetRect, display: true)
                    panel.animator().alphaValue = 1.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.programmaticFrameUpdateCount = max(0, self.programmaticFrameUpdateCount - 1)
                        guard token == self.notchAnimationToken else { return }
                        self.panel?.invalidateShadow()
                        if !self.testNotchSuppressAutoPoll {
                            self.evaluateNotchHover()
                        }
                    }
                })
            } else {
                panel.invalidateShadow()
            }
        } else {
            panel.alphaValue = 1.0
            applyPanelFrame(targetRect, animated: animated)
            if activate {
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                panel.orderFront(nil)
            }
        }
    }

    private func undockFromNotch(reposition: Bool, animated: Bool) {
        cancelPendingNotchTimers()
        notchAnimationToken &+= 1
        notchMachine.undock()
        dragController.isNotchDocked = false
        clearPersistedNotchDock()
        stopNotchMonitoring()
        notchOverlay.hide()

        if let panel {
            panel.alphaValue = 1.0
            if !panel.isVisible {
                panel.orderFront(nil)
            }
        }
        if reposition {
            savedAnchor = nil
            clearPersistedAnchor()
            resizePanel(to: desiredPanelSize, on: panel?.screen ?? screenUnderMouse(), animated: animated)
        }
    }

    private func startNotchMonitoring() {
        if notchMouseGlobalMonitor == nil {
            notchMouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
            ) { [weak self] event in
                if let cg = event.cgEvent,
                   cg.getIntegerValueField(.eventSourceUserData) == SkyDiveSyntheticEventTag {
                    return
                }
                Task { @MainActor in
                    guard let self, !self.testNotchSuppressAutoPoll else { return }
                    self.evaluateNotchHover()
                }
            }
        }
        if notchMouseLocalMonitor == nil {
            notchMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                if let cg = event.cgEvent,
                   cg.getIntegerValueField(.eventSourceUserData) == SkyDiveSyntheticEventTag {
                    return event
                }
                Task { @MainActor in
                    guard let self, !self.testNotchSuppressAutoPoll else { return }
                    self.evaluateNotchHover()
                }
                return event
            }
        }
        if notchPollTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.testNotchSuppressAutoPoll else { return }
                    self.evaluateNotchHover()
                }
            }
            timer.tolerance = 0.04
            notchPollTimer = timer
        }
    }

    private func stopNotchMonitoring() {
        cancelPendingNotchTimers()
        if let g = notchMouseGlobalMonitor {
            NSEvent.removeMonitor(g)
            notchMouseGlobalMonitor = nil
        }
        if let l = notchMouseLocalMonitor {
            NSEvent.removeMonitor(l)
            notchMouseLocalMonitor = nil
        }
        notchPollTimer?.invalidate()
        notchPollTimer = nil
    }

    private func cancelPendingNotchHide() {
        notchHideWorkItem?.cancel()
        notchHideWorkItem = nil
    }

    private func cancelPendingNotchTimers() {
        notchRevealWorkItem?.cancel()
        notchRevealWorkItem = nil
        notchHideWorkItem?.cancel()
        notchHideWorkItem = nil
    }

    private func currentNotchCursor() -> NSPoint {
        testNotchCursorProvider?() ?? NSEvent.mouseLocation
    }

    private func currentNotchNow() -> Double {
        testNotchNowProvider?() ?? ProcessInfo.processInfo.systemUptime
    }

    private func shouldKeepNotchPanelOpen() -> Bool {
        if dragController.isDragging || isBackgroundDragging { return true }
        if session.showSettings { return true }
        if session.compactResultVisible { return true }
        if session.state.phase == .confirming || session.state.phase == .guiding { return true }
        if let panel {
            // Keep open while the user is actively focused on / typing in the expanded panel.
            if !session.compact && panel.isKeyWindow && NSApp.isActive { return true }
            if panel.attachedSheet != nil { return true }
            if let children = panel.childWindows, children.contains(where: { $0.isVisible }) { return true }
        }
        if NSApp.windows.contains(where: {
            $0 !== panel && $0.isVisible && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                && String(describing: type(of: $0)).contains("Popover")
        }) {
            return true
        }
        return false
    }

    private func parkedToneForCurrentSession() -> NotchParkedTone {
        if session.state.phase == .confirming || (session.target == .phone && session.phone.agentIsWaiting) {
            return .attention
        }
        if session.isWorking {
            return .working
        }
        if session.inCall || session.voiceActive {
            return .voice
        }
        return .idle
    }

    private func refreshNotchOverlayForCurrentState() {
        guard notchDropCandidateDisplayID == nil else { return }
        guard case .dockedHidden(let displayID) = notchMachine.mode else {
            notchOverlay.hide()
            return
        }
        let screens = Self.currentScreenAreas()
        guard let screen = NotchDockPolicy.resolveDockedScreen(
            dockDisplayID: displayID,
            in: screens,
            fallbackDisplayID: screenUnderMouse().map(Self.displayID(for:))
        ) else {
            notchOverlay.hide()
            return
        }
        notchOverlay.showParked(
            on: screen,
            tone: parkedToneForCurrentSession(),
            hoveringReveal: notchMachine.isHoveringRevealTrigger
        )
    }

    private func evaluateNotchHover(explicitCursor: NSPoint? = nil, explicitNow: Double? = nil) {
        guard notchMachine.mode.isDocked else { return }
        let screens = Self.currentScreenAreas()
        guard !screens.isEmpty else { return }
        let cursor = explicitCursor ?? currentNotchCursor()
        let now = explicitNow ?? currentNotchNow()
        let panelRect = panel.map { Self.panelRect(from: $0.frame) } ?? PanelRect(x: 0, y: 0, width: 0, height: 0)
        let isSynthetic = takeover.isSuppressingSyntheticInput

        let action = notchMachine.tick(
            cursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y)),
            panelFrame: panelRect,
            screens: screens,
            now: now,
            keepOpen: shouldKeepNotchPanelOpen(),
            isSyntheticCursor: isSynthetic
        )

        switch action {
        case .none:
            if notchMachine.mode.isHidden {
                notchRevealWorkItem?.cancel()
                notchRevealWorkItem = nil
                refreshNotchOverlayForCurrentState()
            } else {
                cancelPendingNotchHide()
            }

        case .scheduleRevealCheck(let delay):
            refreshNotchOverlayForCurrentState()
            notchRevealWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, !self.testNotchSuppressAutoPoll else { return }
                    self.evaluateNotchHover()
                }
            }
            notchRevealWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        case .reveal(let displayID):
            let screen = NotchDockPolicy.resolveDockedScreen(dockDisplayID: displayID, in: screens)
            revealFromNotch(on: screen, activate: false, animated: true)

        case .scheduleHideCheck(let delay):
            notchHideWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, !self.testNotchSuppressAutoPoll else { return }
                    self.evaluateNotchHover()
                }
            }
            notchHideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        case .hide(let displayID):
            guard let screen = NotchDockPolicy.resolveDockedScreen(dockDisplayID: displayID, in: screens) else {
                return
            }
            notchAnimationToken &+= 1
            animateTuckIntoNotch(on: screen, token: notchAnimationToken, animated: true)
        }
    }

    /// Deterministic test driver used by `PanelSelfCheck` to verify hover reveal & auto-rehide end-to-end.
    func testSimulateNotchHover(cursor: NSPoint, now: Double) {
        evaluateNotchHover(explicitCursor: cursor, explicitNow: now)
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
        desiredPanelSize = size
        guard let panel else { return }
        let screens = Self.currentScreenAreas()
        guard !screens.isEmpty else { return }

        switch notchMachine.mode {
        case .dockedHidden:
            // Keep panel hidden while docked; updated `desiredPanelSize` will be applied on next reveal.
            return
        case .dockedRevealed(let dockID):
            let preferredID = targetScreen.map(Self.displayID(for:))
            let resolvedScreen = NotchDockPolicy.resolveDockedScreen(
                dockDisplayID: preferredID ?? dockID,
                in: screens,
                fallbackDisplayID: (panel.screen ?? screenUnderMouse()).map(Self.displayID(for:))
            )
            guard let resolvedScreen else { return }
            if resolvedScreen.displayID != dockID {
                notchMachine.dockRevealed(on: resolvedScreen)
                persistNotchDockConfig(NotchDockConfig(displayID: resolvedScreen.displayID))
            }
            let rect = Self.nsRect(
                from: NotchDockPolicy.revealedFrame(
                    size: PanelSize(width: Double(size.width), height: Double(size.height)),
                    on: resolvedScreen
                )
            )
            applyPanelFrame(rect, animated: animated)
            return
        case .floating:
            break
        }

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
            if notchMachine.mode.isDocked {
                revealFromNotch(activate: true, animated: true)
            } else if let panel {
                resizePanel(to: desiredPanelSize, on: screenUnderMouse())
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return
        }
        if notchMachine.mode.isHidden {
            session.expandCompactResult()
            session.warmupNetwork()
            revealFromNotch(activate: true, animated: true)
            return
        }
        if !session.compact && panel?.isKeyWindow == true {
            if case .dockedRevealed(let dockID) = notchMachine.mode,
               let screen = NotchDockPolicy.resolveDockedScreen(
                   dockDisplayID: dockID,
                   in: Self.currentScreenAreas(),
                   fallbackDisplayID: screenUnderMouse().map(Self.displayID(for:))
               ) {
                let cursor = currentNotchCursor()
                dockAndHideIntoNotch(
                    on: screen,
                    cursor: PanelPoint(x: Double(cursor.x), y: Double(cursor.y)),
                    animated: true
                )
            } else {
                session.compact = true
            }
        } else {
            session.expandCompactResult()
            session.warmupNetwork()
            if notchMachine.mode.isDocked {
                revealFromNotch(activate: true, animated: true)
            } else if let panel {
                resizePanel(to: desiredPanelSize, on: screenUnderMouse())
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: - Anchor & Notch Dock Persistence

    private func loadSavedAnchor() -> SavedPanelAnchor? {
        guard let data = UserDefaults.standard.data(forKey: Self.savedAnchorDefaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(SavedPanelAnchor.self, from: data)
    }

    private func loadSavedNotchDock() -> NotchDockConfig? {
        guard let data = UserDefaults.standard.data(forKey: Self.savedNotchDockDefaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(NotchDockConfig.self, from: data)
    }

    private func persistNotchDockConfig(_ config: NotchDockConfig) {
        guard persistenceEnabled else { return }
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.savedNotchDockDefaultsKey)
        }
    }

    private func clearPersistedNotchDock() {
        guard persistenceEnabled else { return }
        UserDefaults.standard.removeObject(forKey: Self.savedNotchDockDefaultsKey)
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
              !dragController.isDragging,
              !isBackgroundDragging,
              !notchMachine.mode.isDocked else { return }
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

    func windowDidResignKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === panel else { return }
        evaluateNotchHover()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        session.compact = false
        session.warmupNetwork()
        if notchMachine.mode.isHidden {
            revealFromNotch(activate: true, animated: true)
        } else {
            panel?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    private func cleanupResources() {
        persistAnchorWorkItem?.cancel()
        persistAnchorWorkItem = nil
        backgroundDragReleaseTimer?.invalidate()
        backgroundDragReleaseTimer = nil
        stopNotchMonitoring()
        notchOverlay.hide()
        sessionDockCancellables.removeAll()
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if let observer = appResignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appResignActiveObserver = nil
        }
        if let observer = appBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appBecomeActiveObserver = nil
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
