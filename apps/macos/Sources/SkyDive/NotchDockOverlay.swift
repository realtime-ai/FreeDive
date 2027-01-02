import AppKit
import DiveCore
import SwiftUI

/// Visual status accent shown on the whisper-thin notch chin while the floating panel is auto-hidden.
enum NotchParkedTone: Equatable {
    case idle
    case working
    case voice
    case attention
}

private final class NotchOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class NotchOverlayViewModel: ObservableObject {
    enum Mode: Equatable {
        case hidden
        case dropHint(pillWidth: CGFloat, topInset: CGFloat, lipHeight: CGFloat)
        case parked(tone: NotchParkedTone, hoveringReveal: Bool)
    }

    @Published var mode: Mode = .hidden
}

/// Non-activating, click-through Dynamic Island overlay rendered right around the MacBook notch
/// (or top-center menu bar edge on non-notch displays) for two subtle cues:
/// 1. Magnetic drop target ("松手藏入灵动岛") while dragging the floating window near the notch.
/// 2. Ultra-thin parked lip tucked beneath the notch while hidden, brightening on hover approach.
@MainActor
final class NotchDockOverlayController {
    private let viewModel = NotchOverlayViewModel()
    private var panel: NotchOverlayPanel?

    func hide() {
        viewModel.mode = .hidden
        panel?.orderOut(nil)
    }

    func showDropHint(on screen: ScreenVisibleArea) {
        let island = NotchDockPolicy.islandRect(for: screen)
        let pillWidth = CGFloat(max(island.width + 44, 236))
        let topInset = CGFloat(island.height)
        let lipHeight: CGFloat = 36
        let pillHeight = topInset + lipHeight

        let padX: CGFloat = 18
        let padBottom: CGFloat = 18
        let winWidth = pillWidth + padX * 2
        let winHeight = pillHeight + padBottom
        let winFrame = NSRect(
            x: (CGFloat(island.midX) - winWidth / 2).rounded(),
            y: (CGFloat(screen.frame.maxY) - winHeight).rounded(),
            width: winWidth,
            height: winHeight
        )

        let p = ensurePanel(frame: winFrame)
        p.setFrame(winFrame, display: true)
        viewModel.mode = .dropHint(pillWidth: pillWidth, topInset: topInset, lipHeight: lipHeight)
        if !p.isVisible {
            p.orderFrontRegardless()
        }
    }

    func showParked(on screen: ScreenVisibleArea, tone: NotchParkedTone, hoveringReveal: Bool) {
        let island = NotchDockPolicy.islandRect(for: screen)
        let topEdge = NotchDockPolicy.effectiveTopEdge(for: screen)

        let winWidth: CGFloat = 120
        let winHeight: CGFloat = 22
        let winFrame = NSRect(
            x: (CGFloat(island.midX) - winWidth / 2).rounded(),
            y: (CGFloat(topEdge + 1) - winHeight).rounded(),
            width: winWidth,
            height: winHeight
        )

        let p = ensurePanel(frame: winFrame)
        p.setFrame(winFrame, display: true)
        viewModel.mode = .parked(tone: tone, hoveringReveal: hoveringReveal)
        if !p.isVisible {
            p.orderFrontRegardless()
        }
    }

    private func ensurePanel(frame: NSRect) -> NotchOverlayPanel {
        if let panel { return panel }
        let p = NotchOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: NotchOverlayContentView(model: viewModel))
        host.sizingOptions = []
        p.contentView = host
        self.panel = p
        return p
    }
}

private struct NotchOverlayContentView: View {
    @ObservedObject var model: NotchOverlayViewModel
    @State private var pulse = false

    private let brandBlue = Color(red: 0.14, green: 0.46, blue: 0.98)
    private let brandCyan = Color(red: 0.24, green: 0.82, blue: 1.0)

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            switch model.mode {
            case .hidden:
                EmptyView()

            case let .dropHint(pillWidth, topInset, lipHeight):
                dropHintBody(pillWidth: pillWidth, topInset: topInset, lipHeight: lipHeight)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))

            case let .parked(tone, hoveringReveal):
                parkedChinBody(tone: tone, hoveringReveal: hoveringReveal)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.22, dampingFraction: 0.84), value: model.mode)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private func dropHintBody(pillWidth: CGFloat, topInset: CGFloat, lipHeight: CGFloat) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 19,
            bottomTrailingRadius: 19,
            topTrailingRadius: 0,
            style: .continuous
        )
        return VStack(spacing: 0) {
            Spacer().frame(height: topInset)
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.to.line.compact")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(brandCyan)
                Text("松手藏入灵动岛")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(height: lipHeight)
        }
        .frame(width: pillWidth, height: topInset + lipHeight)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.05, blue: 0.09).opacity(0.96),
                    Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.96)
                ],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [brandCyan.opacity(0.88), brandBlue.opacity(0.72), brandCyan.opacity(0.88)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                lineWidth: 1.25
            )
        )
        .shadow(color: brandBlue.opacity(0.32), radius: 10, y: 4)
    }

    private func parkedChinBody(tone: NotchParkedTone, hoveringReveal: Bool) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 6,
            bottomTrailingRadius: 6,
            topTrailingRadius: 0,
            style: .continuous
        )
        let accent = accentColor(for: tone, hoveringReveal: hoveringReveal)
        let animatedOpacity: Double = {
            if hoveringReveal { return 0.98 }
            switch tone {
            case .idle: return 0.62
            case .working, .voice, .attention: return pulse ? 0.96 : 0.44
            }
        }()

        return ZStack {
            shape
                .fill(Color(red: 0.04, green: 0.05, blue: 0.08).opacity(hoveringReveal ? 0.96 : 0.90))
            shape
                .strokeBorder(accent.opacity(hoveringReveal ? 0.55 : 0.20), lineWidth: 0.7)
            Capsule()
                .fill(accent.opacity(animatedOpacity))
                .frame(width: hoveringReveal ? 38 : 26, height: hoveringReveal ? 2.6 : 2.0)
                .padding(.top, 1)
        }
        .frame(width: hoveringReveal ? 78 : 58, height: hoveringReveal ? 8.5 : 6.0)
        .shadow(color: accent.opacity(hoveringReveal ? 0.35 : 0.14), radius: hoveringReveal ? 6 : 3, y: 1.5)
    }

    private func accentColor(for tone: NotchParkedTone, hoveringReveal: Bool) -> Color {
        if hoveringReveal && tone == .idle { return brandCyan }
        switch tone {
        case .idle: return Color.white.opacity(0.82)
        case .working: return brandCyan
        case .voice: return Color(red: 0.22, green: 0.88, blue: 0.56)
        case .attention: return Color(red: 0.98, green: 0.62, blue: 0.18)
        }
    }
}
