import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum DiveTheme {
    // Deep-Dive Ocean Palette aligned with OhMyDive AppIcon
    public static let abyssNight   = Color(red: 0.024, green: 0.051, blue: 0.118) // #060D1E
    public static let deepOcean    = Color(red: 0.043, green: 0.173, blue: 0.420) // #0B2C6B
    public static let royalBlue    = Color(red: 0.094, green: 0.376, blue: 0.780) // #1860C7
    public static let electricBlue = Color(red: 0.145, green: 0.490, blue: 0.960) // #257DF5
    public static let luminousCyan = Color(red: 0.220, green: 0.741, blue: 0.973) // #38BDF8
    public static let aquaGlow     = Color(red: 0.176, green: 0.831, blue: 0.749) // #2DD4BF
    public static let amberWarn    = Color(red: 0.960, green: 0.620, blue: 0.043) // #F59E0B
    public static let crimsonStop  = Color(red: 0.937, green: 0.267, blue: 0.267) // #EF4444
    public static let pearlCanvas  = Color(red: 0.945, green: 0.965, blue: 0.992) // #F1F6FD

    public static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.039, green: 0.145, blue: 0.380),
            Color(red: 0.094, green: 0.385, blue: 0.795),
            Color(red: 0.130, green: 0.700, blue: 0.790)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let accentGradient = LinearGradient(
        colors: [electricBlue, luminousCyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let mintGradient = LinearGradient(
        colors: [Color(red: 0.063, green: 0.725, blue: 0.506), aquaGlow],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let amberGradient = LinearGradient(
        colors: [Color(red: 0.92, green: 0.46, blue: 0.06), amberWarn],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let surfaceBackground = Color.primary.opacity(0.05)
    public static let cardStroke = Color.primary.opacity(0.09)
}

/// 旗舰级深海极光大气背景（自适应浅色冰海琉璃 / 深色午夜深海）
public struct OceanAtmosphereBackground: View {
    @Environment(\.colorScheme) private var scheme

    public init() {}

    public var body: some View {
        ZStack {
            (scheme == .dark ? DiveTheme.abyssNight : DiveTheme.pearlCanvas)
                .ignoresSafeArea()

            GeometryReader { geo in
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    DiveTheme.royalBlue.opacity(scheme == .dark ? 0.38 : 0.16),
                                    .clear
                                ],
                                center: .center,
                                startRadius: 10,
                                endRadius: geo.size.width * 0.75
                            )
                        )
                        .frame(width: geo.size.width * 1.4, height: geo.size.width * 1.4)
                        .offset(x: -geo.size.width * 0.32, y: -geo.size.height * 0.28)

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    DiveTheme.aquaGlow.opacity(scheme == .dark ? 0.22 : 0.14),
                                    .clear
                                ],
                                center: .center,
                                startRadius: 10,
                                endRadius: geo.size.width * 0.65
                            )
                        )
                        .frame(width: geo.size.width * 1.1, height: geo.size.width * 1.1)
                        .offset(x: geo.size.width * 0.38, y: -geo.size.height * 0.12)

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    DiveTheme.luminousCyan.opacity(scheme == .dark ? 0.12 : 0.08),
                                    .clear
                                ],
                                center: .center,
                                startRadius: 10,
                                endRadius: geo.size.width * 0.6
                            )
                        )
                        .frame(width: geo.size.width * 1.1, height: geo.size.width * 1.1)
                        .offset(x: 0, y: geo.size.height * 0.42)
                }
                .ignoresSafeArea()
            }
        }
    }
}

/// 真实打包的 OhMyDive 品牌图标（从 Bundle.module 加载高清 PNG，带玻璃高光描边）
public struct OhMyDiveBrandIcon: View {
    public let size: CGFloat
    public var cornerRadius: CGFloat

    public init(size: CGFloat = 44, cornerRadius: CGFloat? = nil) {
        self.size = size
        self.cornerRadius = cornerRadius ?? (size * 0.26)
    }

    public var body: some View {
        Group {
            if let img = Self.loadBundledImage() {
                img
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    DiveTheme.heroGradient
                    Image(systemName: "location.north.fill")
                        .font(.system(size: size * 0.46, weight: .semibold))
                        .foregroundStyle(.white)
                        .rotationEffect(.degrees(-28))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.65), .white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: DiveTheme.royalBlue.opacity(0.32), radius: 10, y: 4)
    }

    private static func loadBundledImage() -> Image? {
        guard let url = Bundle.module.url(forResource: "OhMyDiveIcon", withExtension: "png") else {
            return nil
        }
        #if canImport(UIKit)
        guard let ui = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: ui)
        #elseif canImport(AppKit)
        guard let ns = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: ns)
        #else
        return nil
        #endif
    }
}

/// Liquid Glass 精致磨砂玻璃卡片（带顶部高光镜面边线与柔和景深阴影）
public struct DiveGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    public var cornerRadius: CGFloat
    public var padding: CGFloat

    public init(cornerRadius: CGFloat = 20, padding: CGFloat = 15) {
        self.cornerRadius = cornerRadius
        self.padding = padding
    }

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(scheme == .dark ? Color(red: 0.075, green: 0.118, blue: 0.220).opacity(0.76) : Color.white.opacity(0.84))
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial.opacity(scheme == .dark ? 0.35 : 0.55))
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                .white.opacity(scheme == .dark ? 0.24 : 0.95),
                                .white.opacity(scheme == .dark ? 0.05 : 0.30),
                                DiveTheme.royalBlue.opacity(scheme == .dark ? 0.12 : 0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: scheme == .dark ? Color.black.opacity(0.35) : DiveTheme.deepOcean.opacity(0.07),
                radius: scheme == .dark ? 14 : 12,
                y: 5
            )
    }
}

/// 触感弹簧按压按钮样式
public struct TactileScaleButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// 7 柱动态语音律动声波条
public struct VoiceWaveformStrip: View {
    public init() {}

    public var body: some View {
        TimelineView(.animation(minimumInterval: 0.08)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<7, id: \.self) { idx in
                    let wave = abs(sin(t * 5.2 + Double(idx) * 0.75))
                    Capsule()
                        .fill(DiveTheme.accentGradient)
                        .frame(width: 3.5, height: 6 + CGFloat(wave) * 16)
                }
            }
            .frame(height: 24)
        }
    }
}

public extension View {
    func diveCard(cornerRadius: CGFloat = 20, padding: CGFloat = 15) -> some View {
        modifier(DiveGlassCardModifier(cornerRadius: cornerRadius, padding: padding))
    }
}
