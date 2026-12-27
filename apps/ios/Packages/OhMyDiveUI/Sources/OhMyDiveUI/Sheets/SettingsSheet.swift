import OhMyDiveCore
import SwiftUI

public struct SettingsSheet: View {
    @Bindable private var store: DiveSessionStore
    @Binding private var isDarkMode: Bool
    @State private var hostDraft: String

    public init(store: DiveSessionStore, isDarkMode: Binding<Bool> = .constant(true)) {
        self.store = store
        self._isDarkMode = isDarkMode
        self._hostDraft = State(initialValue: store.cloudConfig.mqttHost)
    }

    public var body: some View {
        ZStack {
            OceanAtmosphereBackground()

            VStack(spacing: 0) {
                HStack {
                    Text("设置与安全护栏")
                        .font(.system(size: 17, weight: .bold))
                    Spacer()
                    Button("完成") {
                        applyHost()
                        store.showSettingsSheet = false
                    }
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(DiveTheme.luminousCyan)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        // Appearance & Cloud
                        VStack(alignment: .leading, spacing: 12) {
                            sectionTitle("外观与云端服务", icon: "cloud.fill", tint: DiveTheme.luminousCyan)

                            Toggle("深海暗色主题", isOn: $isDarkMode)
                                .font(.system(size: 13.5, weight: .medium))
                                .toggleStyle(.switch)
                                .tint(DiveTheme.luminousCyan)

                            Divider()

                            HStack {
                                Text("云端地址")
                                    .font(.system(size: 13.5, weight: .medium))
                                Spacer()
                                TextField("ohmydive.dot.cc", text: $hostDraft)
                                    .textFieldStyle(.plain)
                                    .multilineTextAlignment(.trailing)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(DiveTheme.luminousCyan)
                                    .onSubmit { applyHost() }
                            }

                            HStack {
                                Text("采集架构")
                                    .font(.system(size: 13.5, weight: .medium))
                                Spacer()
                                Text("iOS 27 ScreenCaptureKit · 免扩展")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(DiveTheme.aquaGlow)
                            }
                        }
                        .diveCard(cornerRadius: 18, padding: 15)

                        // Safety guardrails
                        VStack(alignment: .leading, spacing: 12) {
                            sectionTitle("安全护栏", icon: "shield.lefthalf.filled", tint: DiveTheme.amberWarn)

                            Picker("确认级别", selection: $store.safetyLevel) {
                                ForEach(SafetyLevel.allCases) { level in
                                    Text(level.displayName).tag(level)
                                }
                            }
                            .pickerStyle(.menu)

                            Divider()

                            Toggle("记住屏幕共享隐私同意", isOn: $store.hasAcceptedScreenPrivacyConsent)
                                .font(.system(size: 13.5, weight: .medium))
                                .tint(DiveTheme.aquaGlow)
                        }
                        .diveCard(cornerRadius: 18, padding: 15)

                        // Hardware protocols
                        VStack(alignment: .leading, spacing: 12) {
                            sectionTitle("StopWatch 硬件策略", icon: "applewatch", tint: DiveTheme.aquaGlow)

                            Picker("触控协议", selection: $store.hardwareStatus.touchMode) {
                                ForEach(HIDTouchMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.menu)

                            Divider()

                            Picker("中文输入策略", selection: $store.textInputStrategy) {
                                ForEach(TextInputStrategy.allCases) { strategy in
                                    Text(strategy.displayName).tag(strategy)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        .diveCard(cornerRadius: 18, padding: 15)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }
            }
        }
    }

    private func sectionTitle(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(.secondary)
        }
    }

    private func applyHost() {
        let trimmed = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.cloudConfig.mqttHost = trimmed
        if let url = URL(string: "https://\(trimmed)") {
            store.cloudConfig.endpoint = url
        }
    }
}
