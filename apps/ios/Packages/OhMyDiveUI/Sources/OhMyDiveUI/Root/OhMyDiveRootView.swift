import OhMyDiveCore
import SwiftUI

public enum DiveTab: String, CaseIterable, Hashable, Sendable {
    case dive
    case skills
    case hardware

    var title: String {
        switch self {
        case .dive: return "对话"
        case .skills: return "技能"
        case .hardware: return "伴侣"
        }
    }

    var icon: String {
        switch self {
        case .dive: return "sparkles"
        case .skills: return "square.grid.2x2.fill"
        case .hardware: return "applewatch.radiowaves.left.and.right"
        }
    }
}

/// OhMyDive Mobile 旗舰级根视图：
/// 深海极光大气底板 + 自定义悬浮 Liquid Glass 胶囊底栏 + 无缝模式切换 + 隐私与设置 Sheet。
public struct OhMyDiveRootView<ScreenShareAccessory: View>: View {
    @Bindable private var store: DiveSessionStore
    @State private var selectedTab: DiveTab = .dive
    @State private var darkThemePreferred: Bool = true
    @Namespace private var tabNamespace
    private let screenShareAccessory: () -> ScreenShareAccessory

    public init(
        store: DiveSessionStore,
        @ViewBuilder screenShareAccessory: @escaping () -> ScreenShareAccessory
    ) {
        self.store = store
        self.screenShareAccessory = screenShareAccessory
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            OceanAtmosphereBackground()

            VStack(spacing: 0) {
                topChromeBar

                Group {
                    switch selectedTab {
                    case .dive:
                        DiveHomeView(
                            store: store,
                            onOpenHardwareTab: {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                    selectedTab = .hardware
                                }
                            },
                            screenShareAccessory: screenShareAccessory
                        )
                    case .skills:
                        SkillsView(store: store) { prompt in
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                selectedTab = .dive
                            }
                            Task { await store.submitUserPrompt(prompt) }
                        }
                    case .hardware:
                        HardwareView(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.bottom, 74)

            floatingGlassTabBar
                .padding(.horizontal, 26)
                .padding(.bottom, 12)
        }
        .environment(\.colorScheme, darkThemePreferred ? .dark : .light)
        .preferredColorScheme(darkThemePreferred ? .dark : .light)
        .tint(DiveTheme.luminousCyan)
        .sheet(isPresented: $store.showPrivacyConsentSheet) {
            PrivacyConsentSheet(store: store)
                .preferredColorScheme(darkThemePreferred ? .dark : .light)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheet(store: store, isDarkMode: $darkThemePreferred)
                .preferredColorScheme(darkThemePreferred ? .dark : .light)
        }
    }

    private var topChromeBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                OhMyDiveBrandIcon(size: 30, cornerRadius: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text("OhMyDive")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Text(selectedTab == .dive ? "iOS 27 看屏与硬件伴侣" : (selectedTab == .skills ? "场景技能画廊" : "M5Stack StopWatch"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    darkThemePreferred.toggle()
                }
            } label: {
                Image(systemName: darkThemePreferred ? "sun.max.fill" : "moon.stars.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(darkThemePreferred ? DiveTheme.amberWarn : DiveTheme.royalBlue)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(darkThemePreferred ? 0.16 : 0.7), lineWidth: 1))
            }
            .buttonStyle(TactileScaleButtonStyle())
            .accessibilityLabel("切换明暗主题")

            Button {
                store.showSettingsSheet = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(darkThemePreferred ? 0.16 : 0.7), lineWidth: 1))
            }
            .buttonStyle(TactileScaleButtonStyle())
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var floatingGlassTabBar: some View {
        HStack(spacing: 6) {
            ForEach(DiveTab.allCases, id: \.self) { tab in
                let isSelected = selectedTab == tab
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 14, weight: .semibold))
                        Text(tab.title)
                            .font(.system(size: 13, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(DiveTheme.accentGradient)
                                .matchedGeometryEffect(id: "activeTabCapsule", in: tabNamespace)
                                .shadow(color: DiveTheme.electricBlue.opacity(0.45), radius: 8, y: 3)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .background(
            Capsule()
                .fill(darkThemePreferred ? Color(red: 0.06, green: 0.10, blue: 0.20).opacity(0.88) : Color.white.opacity(0.88))
                .overlay(Capsule().fill(.ultraThinMaterial.opacity(0.45)))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(darkThemePreferred ? 0.26 : 0.95), .white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(darkThemePreferred ? 0.45 : 0.12), radius: 18, y: 8)
    }
}

public extension OhMyDiveRootView where ScreenShareAccessory == EmptyView {
    init(store: DiveSessionStore) {
        self.init(store: store, screenShareAccessory: { EmptyView() })
    }
}
