import AppKit
import SwiftUI
import DiveCore

/// Click-through full-screen transparent overlay that visualizes SkyDive's active window border,
/// target spotlight ring, step callout bubble, and expanding water-ripple click effect directly
/// on top of macOS applications. Also manages hardware Bibata Modern Classic cursor replacement
/// while SkyDive is executing.
@MainActor
final class ScreenOverlay {
    enum Style {
        case acting
        case guiding
        case confirming

        var color: Color {
            switch self {
            case .acting: return Color(red: 0.14, green: 0.48, blue: 1.0)
            case .guiding: return Color(red: 0.98, green: 0.54, blue: 0.08)
            case .confirming: return Color(red: 0.95, green: 0.26, blue: 0.22)
            }
        }
    }

    struct ClickRipple: Identifiable {
        let id = UUID()
        let point: CGPoint
        let style: Style
    }

    struct CompletionBadge: Identifiable {
        let id = UUID()
        let point: CGPoint
    }

    @MainActor
    final class State: ObservableObject {
        @Published var windowRect: CGRect?
        @Published var targetRect: CGRect?
        @Published var calloutText: String?
        @Published var style: Style = .acting
        @Published var pulseID = UUID()
        @Published var ripples: [ClickRipple] = []
        @Published var completionBadges: [CompletionBadge] = []
    }

    private let state = State()
    private let systemCursor = SystemCursorOverride()
    private var window: NSWindow?
    private var currentScreenFrame: CGRect = .zero
    private var cursorWindow: NSWindow?
    private var cursorTimer: Timer?
    private var runningCursorWanted = false

    /// True when the macOS hardware cursor is actively replaced with Bibata Modern Classic.
    var isHardwareCursorActive: Bool { systemCursor.isApplied }

    /// Fallback overlay cursor canvas size and hotspot inset (used if hardware cursor override is unavailable
    /// and for offline preview rendering).
    static let runningCursorSize = CGSize(width: 44, height: 44)
    static let runningCursorTipInset: CGFloat = 10

    func startRunningCursor() {
        runningCursorWanted = true
        applyRunningCursorVisual()
    }

    /// Temporarily restores the user's normal macOS cursor and hides target spotlight while the human
    /// is manually interacting (OpenAI Skydive-style polite yield).
    func pauseRunningCursorForHuman() {
        clearTarget()
        stopRunningCursorVisualOnly()
    }

    /// Restores the AI running cursor once the human settles and AI resumes driving.
    func resumeRunningCursorAfterHuman() {
        guard runningCursorWanted else { return }
        applyRunningCursorVisual()
    }

    private func applyRunningCursorVisual() {
        // Primary path: replace the real macOS hardware cursor with Bibata Modern Classic
        // so there is zero frame lag and never a double-arrow ghost during motion.
        if systemCursor.applyBibata() {
            cursorTimer?.invalidate()
            cursorTimer = nil
            cursorWindow?.orderOut(nil)
            return
        }

        // Fallback path: floating click-through Bibata cursor window.
        if cursorWindow == nil {
            let size = ScreenOverlay.runningCursorSize
            let win = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.contentView = NSHostingView(rootView: RunningCursorView())
            cursorWindow = win
        }
        updateCursorPosition()
        cursorWindow?.orderFrontRegardless()
        cursorTimer?.invalidate()
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateCursorPosition()
            }
        }
    }

    private func stopRunningCursorVisualOnly() {
        systemCursor.restore()
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorWindow?.orderOut(nil)
    }

    func stopRunningCursor() {
        runningCursorWanted = false
        stopRunningCursorVisualOnly()
    }

    private func updateCursorPosition() {
        guard let win = cursorWindow else { return }
        let loc = NSEvent.mouseLocation
        let inset = ScreenOverlay.runningCursorTipInset
        let size = ScreenOverlay.runningCursorSize
        let scale = win.backingScaleFactor
        let origin = NSPoint(
            x: (loc.x * scale).rounded() / scale - inset,
            y: (loc.y * scale).rounded() / scale - (size.height - inset)
        )
        if win.frame.origin != origin {
            win.setFrameOrigin(origin)
        }
    }

    /// Plays an expanding multi-ring water ripple at a synthetic click location (Quartz coordinates).
    func clickEffect(quartzPoint: CGPoint, style: Style = .acting) {
        ensureWindow(forQuartzRect: CGRect(x: quartzPoint.x - 1, y: quartzPoint.y - 1, width: 2, height: 2))
        let ripple = ClickRipple(point: toLocalPoint(quartzPoint), style: style)
        state.ripples.append(ripple)
        if state.ripples.count > 10 {
            state.ripples.removeFirst(state.ripples.count - 10)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            state.ripples.removeAll { $0.id == ripple.id }
            orderOutIfEmpty()
        }
    }

    /// Shows a brief (~1.25s) animated green checkmark badge next to the current mouse cursor
    /// (or an explicit Quartz point) when a task completes successfully.
    func showCompletionCheckmark(atQuartzPoint explicitPoint: CGPoint? = nil) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let quartzPoint: CGPoint
        if let explicitPoint {
            quartzPoint = explicitPoint
        } else {
            let appKitLoc = NSEvent.mouseLocation
            quartzPoint = CGPoint(x: appKitLoc.x, y: primaryHeight - appKitLoc.y)
        }
        ensureWindow(forQuartzRect: CGRect(x: quartzPoint.x - 1, y: quartzPoint.y - 1, width: 2, height: 2))
        let local = toLocalPoint(quartzPoint)
        // Offset slightly down-right from the arrow hotspot so the badge frames the cursor cleanly.
        let badge = CompletionBadge(point: CGPoint(x: local.x + 22, y: local.y + 22))
        state.completionBadges.append(badge)
        if state.completionBadges.count > 4 {
            state.completionBadges.removeFirst(state.completionBadges.count - 4)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1300))
            state.completionBadges.removeAll { $0.id == badge.id }
            orderOutIfEmpty()
        }
    }

    private func orderOutIfEmpty() {
        if state.windowRect == nil,
           state.targetRect == nil,
           state.calloutText == nil,
           state.ripples.isEmpty,
           state.completionBadges.isEmpty {
            window?.orderOut(nil)
        }
    }

    func showWindowBorder(quartzRect: CGRect, style: Style = .acting) {
        ensureWindow(forQuartzRect: quartzRect)
        state.windowRect = toLocalRect(quartzRect)
        state.style = style
    }

    func highlight(quartzRect: CGRect, callout: String, style: Style) {
        ensureWindow(forQuartzRect: quartzRect)
        state.targetRect = toLocalRect(quartzRect)
        state.calloutText = callout
        state.style = style
        state.pulseID = UUID()
    }

    func highlightPoint(quartzPoint: CGPoint, callout: String, style: Style) {
        let box = CGRect(x: quartzPoint.x - 24, y: quartzPoint.y - 24, width: 48, height: 48)
        highlight(quartzRect: box, callout: callout, style: style)
    }

    func clearTarget() {
        state.targetRect = nil
        state.calloutText = nil
    }

    func hide() {
        stopRunningCursor()
        state.windowRect = nil
        state.targetRect = nil
        state.calloutText = nil
        state.ripples.removeAll()
        state.completionBadges.removeAll()
        window?.orderOut(nil)
    }

    private func ensureWindow(forQuartzRect quartzRect: CGRect) {
        let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900)
        let appKitBox = DisplayLayout.quartzToAppKit(
            rect: CropBox(x: quartzRect.minX, y: quartzRect.minY, width: quartzRect.width, height: quartzRect.height),
            primaryHeight: primaryHeight
        )
        let appKitCenter = CGPoint(x: appKitBox.minX + appKitBox.width / 2, y: appKitBox.minY + appKitBox.height / 2)
        let targetScreen = NSScreen.screens.first { $0.frame.contains(appKitCenter) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }

        if window == nil || currentScreenFrame != screen.frame {
            currentScreenFrame = screen.frame
            let hosting = NSHostingView(rootView: OverlayCanvas(state: state))
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.level = .screenSaver
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.contentView = hosting
            window?.orderOut(nil)
            window = win
        }
        window?.setFrame(screen.frame, display: true)
        window?.orderFrontRegardless()
    }

    private func toLocalPoint(_ quartz: CGPoint) -> CGPoint {
        let r = toLocalRect(CGRect(x: quartz.x, y: quartz.y, width: 0, height: 0))
        return CGPoint(x: r.minX, y: r.minY)
    }

    /// Converts Quartz top-left global display coordinates to SwiftUI top-left local coordinates
    /// inside `currentScreenFrame`.
    private func toLocalRect(_ quartz: CGRect) -> CGRect {
        let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? currentScreenFrame.height)
        let screenQuartz = DisplayLayout.appKitToQuartz(
            rect: CropBox(x: currentScreenFrame.minX, y: currentScreenFrame.minY, width: currentScreenFrame.width, height: currentScreenFrame.height),
            primaryHeight: primaryHeight
        )
        return CGRect(
            x: quartz.minX - CGFloat(screenQuartz.minX),
            y: quartz.minY - CGFloat(screenQuartz.minY),
            width: quartz.width,
            height: quartz.height
        )
    }
}

private struct OverlayCanvas: View {
    @ObservedObject var state: ScreenOverlay.State
    @State private var pulse = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if let win = state.windowRect {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(state.style.color.opacity(0.45), lineWidth: 2.5)
                        .shadow(color: state.style.color.opacity(0.35), radius: 8)
                        .frame(width: max(20, win.width), height: max(20, win.height))
                        .position(x: win.midX, y: win.midY)
                }

                if let target = state.targetRect {
                    let ringW = max(36, target.width + 12)
                    let ringH = max(36, target.height + 12)

                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(state.style.color.opacity(pulse ? 0.15 : 0.7), lineWidth: 3)
                        .frame(width: ringW + (pulse ? 16 : 0), height: ringH + (pulse ? 16 : 0))
                        .position(x: target.midX, y: target.midY)

                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(state.style.color.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(state.style.color, lineWidth: 2.5)
                        )
                        .shadow(color: state.style.color.opacity(0.55), radius: 10)
                        .frame(width: ringW, height: ringH)
                        .position(x: target.midX, y: target.midY)

                    if let text = state.calloutText, !text.isEmpty {
                        let placeAbove = target.minY > 74
                        let badgeY = placeAbove ? max(36, target.minY - 30) : min(geo.size.height - 36, target.maxY + 30)
                        let badgeX = min(max(140, target.midX), geo.size.width - 140)

                        HStack(spacing: 6) {
                            Image(systemName: state.style == .guiding ? "cursorarrow.rays" : state.style == .confirming ? "exclamationmark.shield.fill" : "sparkles")
                                .font(.system(size: 12, weight: .bold))
                            Text(text)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(2)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(state.style.color.opacity(0.95), in: Capsule())
                        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
                        .position(x: badgeX, y: badgeY)
                    }
                }

                ForEach(state.ripples) { ripple in
                    ClickRippleView(color: ripple.style.color)
                        .position(ripple.point)
                }

                ForEach(state.completionBadges) { badge in
                    CompletionCheckmarkView()
                        .position(badge.point)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onChange(of: state.pulseID) { _, _ in
            pulse = false
            withAnimation(.easeOut(duration: 0.9).repeatForever(autoreverses: false)) {
                pulse = true
            }
        }
    }
}

/// Multi-ring expanding water ripple effect centered on the exact click coordinate.
/// Three staggered concentric waves radiate outward with cubic-out deceleration,
/// translucent aqua wash, and crisp inner highlights for legibility on light and dark surfaces.
struct ClickRippleView: View {
    let color: Color
    var initialProgress: CGFloat = 0
    @State private var startDate = Date()

    private static let duration: TimeInterval = 0.72
    private static let highlightAqua = Color(red: 0.42, green: 0.86, blue: 1.0)

    private struct WaveSpec {
        let delay: CGFloat
        let span: CGFloat
        let startDiameter: CGFloat
        let endDiameter: CGFloat
        let maxLineWidth: CGFloat
        let maxOpacity: Double
        let fillOpacity: Double
    }

    private static let waves: [WaveSpec] = [
        WaveSpec(delay: 0.00, span: 0.86, startDiameter: 10, endDiameter: 92, maxLineWidth: 3.0, maxOpacity: 0.96, fillOpacity: 0.18),
        WaveSpec(delay: 0.13, span: 0.80, startDiameter: 8,  endDiameter: 66, maxLineWidth: 2.3, maxOpacity: 0.85, fillOpacity: 0.13),
        WaveSpec(delay: 0.26, span: 0.74, startDiameter: 6,  endDiameter: 44, maxLineWidth: 1.6, maxOpacity: 0.70, fillOpacity: 0.08)
    ]

    private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let inv = 1 - t
        return 1 - inv * inv * inv
    }

    var body: some View {
        Group {
            if initialProgress > 0 {
                rippleCanvas(progress: initialProgress)
            } else {
                TimelineView(.animation) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(startDate)
                    let p = CGFloat(min(1, max(0, elapsed / Self.duration)))
                    rippleCanvas(progress: p)
                }
                .onAppear {
                    startDate = Date()
                }
            }
        }
        .frame(width: 120, height: 120)
        .allowsHitTesting(false)
    }

    private func rippleCanvas(progress: CGFloat) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            // 1. Brief water-drop impact core at the exact click point.
            let dropT = min(1, max(0, progress / 0.36))
            if dropT < 1 {
                let dropEase = easeOutCubic(dropT)
                let dropAlpha = Double(1 - dropEase)
                let radius = 7.5 * (1 - 0.35 * dropEase)
                let dropRect = CGRect(
                    x: center.x - radius,
                    y: center.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                context.fill(
                    Path(ellipseIn: dropRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            .white.opacity(0.95 * dropAlpha),
                            Self.highlightAqua.opacity(0.75 * dropAlpha),
                            color.opacity(0.0)
                        ]),
                        center: center,
                        startRadius: 0,
                        endRadius: radius
                    )
                )
            }

            // 2. Three staggered concentric expanding water ripple waves.
            for spec in Self.waves {
                let localT = min(1, max(0, (progress - spec.delay) / spec.span))
                guard localT > 0 && localT < 1 else { continue }
                let eased = easeOutCubic(localT)
                let fade = pow(Double(1 - localT), 1.15)
                let radius = (spec.startDiameter + (spec.endDiameter - spec.startDiameter) * eased) / 2
                let strokeWidth = max(0.7, spec.maxLineWidth * (1 - 0.65 * eased))
                let ringRect = CGRect(
                    x: center.x - radius,
                    y: center.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                let ringPath = Path(ellipseIn: ringRect)

                // Soft translucent water-ring wash.
                context.fill(
                    ringPath,
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: color.opacity(0), location: 0.62),
                            .init(color: color.opacity(spec.fillOpacity * fade), location: 0.88),
                            .init(color: Self.highlightAqua.opacity(spec.fillOpacity * 0.9 * fade), location: 0.97),
                            .init(color: color.opacity(0), location: 1.0)
                        ]),
                        center: center,
                        startRadius: 0,
                        endRadius: radius
                    )
                )

                // Outer luminous ripple crest with subtle glow.
                context.drawLayer { layer in
                    layer.addFilter(.shadow(color: color.opacity(0.45 * fade), radius: 3.5))
                    layer.stroke(
                        ringPath,
                        with: .linearGradient(
                            Gradient(colors: [
                                Self.highlightAqua.opacity(spec.maxOpacity * fade),
                                color.opacity(spec.maxOpacity * fade),
                                Self.highlightAqua.opacity(spec.maxOpacity * 0.9 * fade)
                            ]),
                            startPoint: CGPoint(x: ringRect.minX, y: ringRect.minY),
                            endPoint: CGPoint(x: ringRect.maxX, y: ringRect.maxY)
                        ),
                        lineWidth: strokeWidth
                    )
                }

                // Crisp inner specular rim for high contrast on dark surfaces.
                let innerRadius = max(1, radius - strokeWidth * 0.45)
                let innerRect = CGRect(
                    x: center.x - innerRadius,
                    y: center.y - innerRadius,
                    width: innerRadius * 2,
                    height: innerRadius * 2
                )
                context.stroke(
                    Path(ellipseIn: innerRect),
                    with: .color(.white.opacity(0.42 * fade)),
                    lineWidth: max(0.4, strokeWidth * 0.36)
                )
            }
        }
    }
}

/// Animated emerald green completion checkmark badge rendered beside the cursor
/// for ~1.25s when a task finishes cleanly: pop-in circle, expanding soft halo,
/// stroke-drawn checkmark, brief hold, and silky fade-out.
struct CompletionCheckmarkView: View {
    var initialProgress: CGFloat = 0
    @State private var startDate = Date()

    private static let duration: TimeInterval = 1.25
    private static let emeraldLight = Color(red: 0.20, green: 0.85, blue: 0.56)
    private static let emeraldDeep = Color(red: 0.06, green: 0.68, blue: 0.45)

    private func easeOutBack(_ t: CGFloat) -> CGFloat {
        let c1: CGFloat = 1.70158
        let c3 = c1 + 1
        let x = t - 1
        return 1 + c3 * x * x * x + c1 * x * x
    }

    private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let inv = 1 - t
        return 1 - inv * inv * inv
    }

    var body: some View {
        Group {
            if initialProgress > 0 {
                badgeCanvas(progress: initialProgress)
            } else {
                TimelineView(.animation) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(startDate)
                    let p = CGFloat(min(1, max(0, elapsed / Self.duration)))
                    badgeCanvas(progress: p)
                }
                .onAppear {
                    startDate = Date()
                }
            }
        }
        .frame(width: 68, height: 68)
        .allowsHitTesting(false)
    }

    private func badgeCanvas(progress: CGFloat) -> some View {
        Canvas { context, size in
            guard progress < 1 else { return }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            // Overall fade out during the tail (0.76 -> 1.00).
            let fadeOutT = min(1, max(0, (progress - 0.76) / 0.24))
            let alpha = Double(1 - easeOutCubic(fadeOutT))

            // 1. Expanding soft emerald halo pulse (0.04 -> 0.58).
            let haloT = min(1, max(0, (progress - 0.04) / 0.54))
            if haloT > 0 && haloT < 1 {
                let haloEase = easeOutCubic(haloT)
                let haloRadius = 12 + 17 * haloEase
                let haloAlpha = Double(1 - haloT) * 0.55 * alpha
                let haloRect = CGRect(
                    x: center.x - haloRadius,
                    y: center.y - haloRadius,
                    width: haloRadius * 2,
                    height: haloRadius * 2
                )
                context.stroke(
                    Path(ellipseIn: haloRect),
                    with: .color(Self.emeraldLight.opacity(haloAlpha)),
                    lineWidth: max(0.8, 2.6 * (1 - 0.65 * haloEase))
                )
            }

            // 2. Pop-in badge circle (0.00 -> 0.22).
            let popT = min(1, max(0, progress / 0.22))
            let scale = max(0.01, easeOutBack(popT)) * (1 + 0.08 * easeOutCubic(fadeOutT))
            let radius = 12.5 * scale
            let circleRect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            let circlePath = Path(ellipseIn: circleRect)

            context.drawLayer { layer in
                layer.opacity = alpha
                layer.addFilter(.shadow(color: .black.opacity(0.24), radius: 4, x: 0, y: 2))
                layer.fill(
                    circlePath,
                    with: .linearGradient(
                        Gradient(colors: [Self.emeraldLight, Self.emeraldDeep]),
                        startPoint: CGPoint(x: circleRect.minX, y: circleRect.minY),
                        endPoint: CGPoint(x: circleRect.maxX, y: circleRect.maxY)
                    )
                )
                layer.stroke(circlePath, with: .color(.white.opacity(0.92)), lineWidth: 1.8)
            }

            // 3. Stroke-drawn white checkmark (0.14 -> 0.44).
            let checkT = min(1, max(0, (progress - 0.14) / 0.30))
            if checkT > 0 {
                var check = Path()
                check.move(to: CGPoint(x: center.x - 5.2 * scale, y: center.y + 0.3 * scale))
                check.addLine(to: CGPoint(x: center.x - 1.3 * scale, y: center.y + 4.2 * scale))
                check.addLine(to: CGPoint(x: center.x + 5.6 * scale, y: center.y - 3.6 * scale))
                let trimmed = check.trimmedPath(from: 0, to: easeOutCubic(checkT))
                context.stroke(
                    trimmed,
                    with: .color(.white.opacity(alpha)),
                    style: StrokeStyle(lineWidth: 2.4 * scale, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }
}

/// Renders the authentic Bibata Modern Classic arrow cursor (from spheres0/macursor),
/// aligned so its hotspot `(6.9, 2.1)` sits at `(runningCursorTipInset, runningCursorTipInset)`.
struct RunningCursorView: View {
    var body: some View {
        let inset = ScreenOverlay.runningCursorTipInset
        let hot = BibataCursorAsset.arrowHotSpot
        let cursorSize = BibataCursorAsset.arrowSize
        ZStack(alignment: .topLeading) {
            Image(nsImage: BibataCursorAsset.arrowNSImage)
                .interpolation(.high)
                .resizable()
                .frame(width: cursorSize.width, height: cursorSize.height)
                .offset(x: inset - hot.x, y: inset - hot.y)
        }
        .frame(
            width: ScreenOverlay.runningCursorSize.width,
            height: ScreenOverlay.runningCursorSize.height,
            alignment: .topLeading
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
