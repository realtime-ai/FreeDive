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
/// 深海极光大气底板 + 全局状态提示条 + 自定义悬浮 Liquid Glass 胶囊底栏 + 无缝模式切换 + 隐私与设置 Sheet。
public struct OhMyDiveRootView<ScreenShareAccessory: View>: View {
    @Bindable private var store: DiveSessionStore
    @State private var selectedTab: DiveTab = .dive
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

                if let banner = store.statusBanner, !banner.isEmpty {
                    globalStatusBanner(banner)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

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
                        HardwareView(store: store) { demoPrompt in
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                selectedTab = .dive
                            }
                            Task { await store.submitUserPrompt(demoPrompt) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.bottom, 74)

            floatingGlassTabBar
                .padding(.horizontal, 26)
                .padding(.bottom, 12)
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: store.statusBanner)
        .environment(\.colorScheme, store.darkThemePreferred ? .dark : .light)
        .preferredColorScheme(store.darkThemePreferred ? .dark : .light)
        .tint(DiveTheme.luminousCyan)
        .sheet(isPresented: $store.showPrivacyConsentSheet, onDismiss: {
            store.consumePendingScreenShareAfterConsent()
        }) {
            PrivacyConsentSheet(store: store)
                .preferredColorScheme(store.darkThemePreferred ? .dark : .light)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheet(store: store, isDarkMode: $store.darkThemePreferred)
                .preferredColorScheme(store.darkThemePreferred ? .dark : .light)
        }
    }

    private func globalStatusBanner(_ text: String) -> some View {
        let isAlert = text.contains("失败") || text.contains("急停") || text.contains("断开") || text.contains("拒绝") || text.contains("未获得") || text.contains("暂停")
        let isSuccess = text.contains("通过") || text.contains("连接正常") || text.contains("已加密保存") || text.contains("恢复")
        let tint: Color = isAlert ? DiveTheme.amberWarn : (isSuccess ? DiveTheme.aquaGlow : DiveTheme.luminousCyan)
        let icon: String = isAlert ? "exclamationmark.triangle.fill" : (isSuccess ? "checkmark.circle.fill" : "info.circle.fill")

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                store.dismissStatusBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.45), lineWidth: 1)
        )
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
                    store.darkThemePreferred.toggle()
                }
            } label: {
                Image(systemName: store.darkThemePreferred ? "sun.max.fill" : "moon.stars.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(store.darkThemePreferred ? DiveTheme.amberWarn : DiveTheme.royalBlue)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(store.darkThemePreferred ? 0.16 : 0.7), lineWidth: 1))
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
                    .overlay(Circle().strokeBorder(.white.opacity(store.darkThemePreferred ? 0.16 : 0.7), lineWidth: 1))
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
                    .contentShape(Capsule())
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
                .fill(store.darkThemePreferred ? Color(red: 0.06, green: 0.10, blue: 0.20).opacity(0.88) : Color.white.opacity(0.88))
                .overlay(Capsule().fill(.ultraThinMaterial.opacity(0.45)))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(store.darkThemePreferred ? 0.26 : 0.95), .white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(store.darkThemePreferred ? 0.45 : 0.12), radius: 18, y: 8)
    }
}

public extension OhMyDiveRootView where ScreenShareAccessory == EmptyView {
    init(store: DiveSessionStore) {
        self.init(store: store, screenShareAccessory: { EmptyView() })
    }
}
