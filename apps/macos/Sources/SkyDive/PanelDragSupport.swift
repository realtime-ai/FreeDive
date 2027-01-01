import AppKit
import DiveCore
import SwiftUI

/// Bridges AppKit live window dragging, multi-display clamping, and position reset
/// between SwiftUI surfaces (`CommandPanel`) and `AppController`.
@MainActor
final class PanelDragController {
    var onLiveDragFrame: ((NSRect, NSPoint) -> NSRect)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragEnded: ((NSRect, NSPoint) -> Void)?
    var onResetPosition: (() -> Void)?
    var onToggleCompact: (() -> Void)?
    var isCompactProvider: (() -> Bool)?

    /// Resolves global AppKit screen coordinates for a mouse event.
    /// Defaults to hardware `NSEvent.mouseLocation` so live drags never suffer
    /// window-origin feedback jitter; tests may override this for synthetic drags.
    var screenPointProvider: (NSEvent, NSWindow) -> NSPoint = { _, _ in NSEvent.mouseLocation }

    private(set) var isDragging = false

    func beginDrag() {
        guard !isDragging else { return }
        isDragging = true
        onDragStateChanged?(true)
    }

    func clampLiveDrag(proposedFrame: NSRect, cursor: NSPoint) -> NSRect {
        onLiveDragFrame?(proposedFrame, cursor) ?? proposedFrame
    }

    func endDrag(finalFrame: NSRect, cursor: NSPoint) {
        let wasDragging = isDragging
        isDragging = false
        if wasDragging {
            onDragStateChanged?(false)
        }
        onDragEnded?(finalFrame, cursor)
    }

    func cancelDragIfNeeded() {
        guard isDragging else { return }
        isDragging = false
        onDragStateChanged?(false)
    }

    func resetPosition() {
        onResetPosition?()
    }

    func toggleCompact() {
        onToggleCompact?()
    }
}

/// Transparent AppKit overlay that distinguishes short clicks from drags (`>= 4pt`),
/// allowing surfaces like the compact floating island and header bar to both click and drag smoothly
/// on the very first gesture even while another application is frontmost.
struct PanelDragSurface: NSViewRepresentable {
    let dragController: PanelDragController
    var showsGrabCursor: Bool = true
    var accessibilityButtonLabel: String? = nil
    var onClick: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onHoverChanged: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> PanelDragHandleNSView {
        let view = PanelDragHandleNSView(dragController: dragController)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: PanelDragHandleNSView, context: Context) {
        nsView.dragController = dragController
        nsView.showsGrabCursor = showsGrabCursor
        nsView.accessibilityButtonLabel = accessibilityButtonLabel
        nsView.onClick = onClick
        nsView.onDoubleClick = onDoubleClick
        nsView.onDismiss = onDismiss
        nsView.onHoverChanged = onHoverChanged
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

final class PanelDragHandleNSView: NSView {
    var dragController: PanelDragController
    var showsGrabCursor: Bool = true
    var accessibilityButtonLabel: String?
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private var isTracking = false
    private var didDrag = false
    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?
    private var pushedClosedHand = false
    private var hoverTrackingArea: NSTrackingArea?

    init(dragController: PanelDragController) {
        self.dragController = dragController
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if showsGrabCursor {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        if !isTracking {
            onHoverChanged?(false)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            let wasDragging = didDrag
            resetTrackingState()
            if wasDragging {
                dragController.cancelDragIfNeeded()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.buttonNumber == 0, let window else { return }
        isTracking = true
        didDrag = false
        dragStartMouseScreen = dragController.screenPointProvider(event, window)
        dragStartWindowOrigin = window.frame.origin
        if onClick == nil && showsGrabCursor {
            pushClosedHandIfNeeded()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTracking,
              let window,
              let startMouse = dragStartMouseScreen,
              let startOrigin = dragStartWindowOrigin else { return }

        let currentMouse = dragController.screenPointProvider(event, window)
        let dx = currentMouse.x - startMouse.x
        let dy = currentMouse.y - startMouse.y

        if !didDrag {
            guard hypot(dx, dy) >= CGFloat(PanelPlacement.dragThreshold) else { return }
            didDrag = true
            pushClosedHandIfNeeded()
            dragController.beginDrag()
            onHoverChanged?(true)
        }

        let proposed = NSRect(
            x: startOrigin.x + dx,
            y: startOrigin.y + dy,
            width: window.frame.width,
            height: window.frame.height
        )
        let clamped = dragController.clampLiveDrag(proposedFrame: proposed, cursor: currentMouse)
        window.setFrameOrigin(clamped.origin)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTracking else { return }
        let wasDragging = didDrag
        let currentWindow = window
        let endMouse = currentWindow.map { dragController.screenPointProvider(event, $0) }
        resetTrackingState()

        if wasDragging {
            if let currentWindow, let endMouse {
                dragController.endDrag(finalFrame: currentWindow.frame, cursor: endMouse)
            } else {
                dragController.cancelDragIfNeeded()
            }
            return
        }

        if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
        } else if let onClick {
            onClick()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let isCompact = dragController.isCompactProvider?() ?? false
        let toggleItem = NSMenuItem(
            title: isCompact ? "展开 OhMyDive" : "收起为悬浮胶囊",
            action: #selector(handleToggleCompact),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let resetItem = NSMenuItem(
            title: "回到顶部居中",
            action: #selector(handleResetPosition),
            keyEquivalent: ""
        )
        resetItem.target = self
        menu.addItem(resetItem)

        if onDismiss != nil {
            menu.addItem(.separator())
            let dismissItem = NSMenuItem(
                title: "收起结果提示",
                action: #selector(handleDismiss),
                keyEquivalent: ""
            )
            dismissItem.target = self
            menu.addItem(dismissItem)
        }
        return menu
    }

    @objc private func handleToggleCompact() {
        dragController.toggleCompact()
    }

    @objc private func handleResetPosition() {
        dragController.resetPosition()
    }

    @objc private func handleDismiss() {
        onDismiss?()
    }

    private func pushClosedHandIfNeeded() {
        guard !pushedClosedHand else { return }
        NSCursor.closedHand.push()
        pushedClosedHand = true
    }

    private func popClosedHandIfNeeded() {
        guard pushedClosedHand else { return }
        NSCursor.pop()
        pushedClosedHand = false
    }

    private func resetTrackingState() {
        popClosedHandIfNeeded()
        isTracking = false
        didDrag = false
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool {
        accessibilityButtonLabel != nil
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        accessibilityButtonLabel != nil ? .button : super.accessibilityRole()
    }

    override func accessibilityLabel() -> String? {
        accessibilityButtonLabel ?? super.accessibilityLabel()
    }

    override func isAccessibilityEnabled() -> Bool {
        true
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        return true
    }
}

/// Subtle top-center grabber bar overlaid in the expanded panel's top margin (does not shift header layout).
struct PanelTopGrabBar: View {
    let dragController: PanelDragController
    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            Capsule()
                .fill(Color.primary.opacity(isHovering ? 0.36 : 0.16))
                .frame(width: isHovering ? 42 : 34, height: 4)
                .padding(.top, 6)
                .animation(.easeOut(duration: 0.14), value: isHovering)
        }
        .frame(width: 148, height: 16)
        .overlay {
            PanelDragSurface(
                dragController: dragController,
                showsGrabCursor: true,
                onDoubleClick: { dragController.resetPosition() },
                onHoverChanged: { isHovering = $0 }
            )
        }
        .help("按住拖动可自由移动悬浮窗，双击或右键可回到顶部居中")
    }
}

/// Compact 6-dot tactile grip signaling that the floating island / result capsule can be dragged.
struct CompactDragGrip: View {
    var highlighted: Bool = false

    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.2, height: 2.2)
                    Circle().frame(width: 2.2, height: 2.2)
                }
            }
        }
        .foregroundStyle(.white.opacity(highlighted ? 0.76 : 0.36))
        .animation(.easeOut(duration: 0.14), value: highlighted)
    }
}
