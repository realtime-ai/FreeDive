import AppKit
import SwiftUI

/// Native AppKit drag source carrying the `.app` bundle file URL (`public.file-url`)
/// so users can drag `OhMyDive.app` directly from the floating panel into macOS System Settings
/// (`Privacy & Security → Screen & System Audio Recording` or `Accessibility`).
///
/// Using an `NSView` subclass with `mouseDownCanMoveWindow = false` and `acceptsFirstMouse = true`
/// ensures dragging the icon never drags the borderless floating window and works on the very first
/// gesture even while System Settings is the active frontmost window.
struct DraggableAppBundleOverlay: NSViewRepresentable {
    let appURL: URL?
    let icon: NSImage
    let onHoverChanged: (Bool) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onDragFinished: (Bool) -> Void
    let onTap: () -> Void

    func makeNSView(context: Context) -> DraggableAppTileView {
        let view = DraggableAppTileView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: DraggableAppTileView, context: Context) {
        nsView.appURL = appURL
        nsView.dragIcon = icon
        nsView.onHoverChanged = onHoverChanged
        nsView.onDragStateChanged = onDragStateChanged
        nsView.onDragFinished = onDragFinished
        nsView.onTap = onTap
    }
}

final class DraggableAppTileView: NSView, NSDraggingSource {
    var appURL: URL?
    var dragIcon: NSImage = OhMyDiveBrand.appIconNSImage
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragFinished: ((Bool) -> Void)?
    var onTap: (() -> Void)?

    private var mouseDownLocation: NSPoint?
    private var didStartDrag = false
    private var pushedCursor = false
    private var hoverTrackingArea: NSTrackingArea?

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

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            popCursorIfNeeded()
        }
    }

    private func popCursorIfNeeded() {
        if pushedCursor {
            NSCursor.pop()
            pushedCursor = false
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if appURL != nil {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = convert(event.locationInWindow, from: nil)
        didStartDrag = false
        if appURL != nil && !pushedCursor {
            NSCursor.closedHand.push()
            pushedCursor = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let appURL, let start = mouseDownLocation else { return }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - start.x, current.y - start.y)
        guard distance >= 4 else { return }

        didStartDrag = true
        popCursorIfNeeded()
        onDragStateChanged?(true)

        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let previewSize = NSSize(width: 52, height: 52)
        let previewOrigin = NSPoint(
            x: current.x - previewSize.width / 2,
            y: current.y - previewSize.height / 2
        )
        let rendered = renderedDragPreview(size: previewSize)
        item.setDraggingFrame(NSRect(origin: previewOrigin, size: previewSize), contents: rendered)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        popCursorIfNeeded()
        if !didStartDrag {
            onTap?()
        }
        mouseDownLocation = nil
        didStartDrag = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        popCursorIfNeeded()
        onDragStateChanged?(false)
        onDragFinished?(operation != [])
    }

    private func renderedDragPreview(size: NSSize) -> NSImage {
        let icon = dragIcon
        return NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
    }
}

/// Visual draggable `OhMyDive.app` handle used in both the permission onboarding card
/// and the Settings permissions row.
struct DraggableAppBadge: View {
    enum Style {
        case card
        case compact
    }

    let appURL: URL?
    let style: Style
    let onDragStarted: () -> Void
    let onDragFinished: (Bool) -> Void
    let onTap: () -> Void

    @State private var isHovering = false
    @State private var isDragging = false

    private let brandBlue = Color(red: 0.12, green: 0.40, blue: 0.94)

    var body: some View {
        Group {
            switch style {
            case .card:
                cardContent
            case .compact:
                compactContent
            }
        }
        .overlay {
            DraggableAppBundleOverlay(
                appURL: appURL,
                icon: OhMyDiveBrand.appIconNSImage,
                onHoverChanged: { isHovering = $0 },
                onDragStateChanged: { dragging in
                    isDragging = dragging
                    if dragging { onDragStarted() }
                },
                onDragFinished: { succeeded in
                    isDragging = false
                    onDragFinished(succeeded)
                },
                onTap: onTap
            )
        }
        .scaleEffect(isDragging ? 0.95 : (isHovering ? 1.02 : 1.0))
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .animation(.easeOut(duration: 0.14), value: isDragging)
        .help(appURL != nil
              ? "按住不放，直接拖到「系统设置 → 屏幕与系统音频录制 / 辅助功能」列表中"
              : "未找到 OhMyDive.app，请将应用放到「应用程序」目录后再拖入授权")
    }

    private var cardContent: some View {
        VStack(spacing: 5) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: OhMyDiveBrand.appIconNSImage)
                    .interpolation(.high)
                    .resizable()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 9.5, style: .continuous))
                    .shadow(color: brandBlue.opacity(0.28), radius: 5, y: 2)
                Image(systemName: "hand.draw.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3.5)
                    .background(brandBlue, in: Circle())
                    .offset(x: 4, y: 4)
            }
            Text("按住拖我")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isHovering || isDragging ? brandBlue : .primary)
        }
        .frame(width: 78, height: 74)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDragging ? brandBlue.opacity(0.16) : Color(nsColor: .controlBackgroundColor).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    (isHovering || isDragging ? brandBlue : Color.orange).opacity(isDragging ? 0.9 : 0.65),
                    style: StrokeStyle(lineWidth: 1.4, dash: [4, 3])
                )
        )
    }

    private var compactContent: some View {
        HStack(spacing: 6) {
            Image(nsImage: OhMyDiveBrand.appIconNSImage)
                .interpolation(.high)
                .resizable()
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            Text(isDragging ? "拖放到系统设置列表…" : "拖我到系统设置授权")
                .font(.caption.weight(.medium))
                .foregroundStyle(isHovering || isDragging ? brandBlue : .primary)
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(
            Capsule()
                .fill(isDragging ? brandBlue.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.9))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    (isHovering || isDragging ? brandBlue : Color.primary.opacity(0.28)),
                    style: StrokeStyle(lineWidth: 1.1, dash: [3.5, 2.5])
                )
        )
    }
}
