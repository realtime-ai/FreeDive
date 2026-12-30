import OhMyDiveCore
import SwiftUI

public struct SettingsSheet: View {
    @Bindable private var store: DiveSessionStore
    @Binding private var isDarkMode: Bool
    @State private var hostDraft: String
    @State private var baseURLDraft: String
    @State private var modelDraft: String
    @State private var apiKeyDraft: String = ""
    @State private var connectionResult: String?

    public init(store: DiveSessionStore, isDarkMode: Binding<Bool> = .constant(true)) {
        self.store = store
        self._isDarkMode = isDarkMode
        self._hostDraft = State(initialValue: store.cloudConfig.mqttHost)
        self._baseURLDraft = State(initialValue: store.aiConfig.baseURL)
        self._modelDraft = State(initialValue: store.aiConfig.model)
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
                        applyDrafts()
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
                        // AI Model & Keychain API Key
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                sectionTitle("AI 大模型配置（Keychain 加密）", icon: "sparkles", tint: DiveTheme.luminousCyan)
                                Spacer()
                                Text(store.hasAPIKey ? "Key 已安全保存" : "未配置 Key")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background((store.hasAPIKey ? DiveTheme.aquaGlow : DiveTheme.amberWarn).opacity(0.16), in: Capsule())
                                    .foregroundStyle(store.hasAPIKey ? DiveTheme.aquaGlow : DiveTheme.amberWarn)
                            }

                            Toggle("启用云端大模型规划", isOn: $store.aiConfig.enabled)
                                .font(.system(size: 13.5, weight: .medium))
                                .toggleStyle(.switch)
                                .tint(DiveTheme.luminousCyan)

                            Divider()

                            HStack {
                                Text("接口地址")
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                TextField("https://api.deepseek.com/v1", text: $baseURLDraft)
                                    .textFieldStyle(.plain)
                                    .multilineTextAlignment(.trailing)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(DiveTheme.luminousCyan)
                                    .onSubmit { applyDrafts() }
                            }

                            HStack {
                                Text("模型名称")
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                TextField(AIConfig.defaultModel, text: $modelDraft)
                                    .textFieldStyle(.plain)
                                    .multilineTextAlignment(.trailing)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(DiveTheme.luminousCyan)
                                    .onSubmit { applyDrafts() }
                            }

                            Toggle("随请求附带屏幕截图（视觉模型）", isOn: $store.aiConfig.sendScreenImage)
                                .font(.system(size: 13, weight: .medium))
                                .toggleStyle(.switch)
                                .tint(DiveTheme.aquaGlow)

                            if store.aiConfig.isDeepSeekFlashModel {
                                Text("已启用 DeepSeek 最新 Flash 多模态模型（自动关闭慢思考以降低真机操作延迟）")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }

                            Divider()

                            SecureField("输入 DeepSeek / OpenAI API Key…", text: $apiKeyDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .padding(10)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                            HStack(spacing: 8) {
                                Button {
                                    applyDrafts()
                                    do {
                                        try store.saveAPIKey(apiKeyDraft)
                                        apiKeyDraft = ""
                                        connectionResult = "API Key 已加密保存至系统钥匙串"
                                    } catch {
                                        connectionResult = error.localizedDescription
                                    }
                                } label: {
                                    Text("保存 Key")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(DiveTheme.accentGradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(TactileScaleButtonStyle())
                                .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                Button {
                                    applyDrafts()
                                    Task {
                                        connectionResult = await store.testAIConnection()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if store.isTestingAIConnection {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text("测试连接")
                                    }
                                    .font(.system(size: 12, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DiveTheme.cardStroke, lineWidth: 1))
                                }
                                .buttonStyle(TactileScaleButtonStyle())
                                .disabled(!store.hasAPIKey || store.isTestingAIConnection)

                                if store.hasAPIKey {
                                    Button {
                                        try? store.clearAPIKey()
                                        connectionResult = "已清除钥匙串中的 API Key"
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(DiveTheme.crimsonStop)
                                            .frame(width: 34, height: 32)
                                            .background(DiveTheme.crimsonStop.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(TactileScaleButtonStyle())
                                }
                            }

                            if let result = connectionResult {
                                Text(result)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .diveCard(cornerRadius: 18, padding: 15)

                        // Appearance & Cloud
                        VStack(alignment: .leading, spacing: 12) {
                            sectionTitle("外观与看屏采集", icon: "cloud.fill", tint: DiveTheme.luminousCyan)

                            Toggle("深海暗色主题", isOn: $isDarkMode)
                                .font(.system(size: 13.5, weight: .medium))
                                .toggleStyle(.switch)
                                .tint(DiveTheme.luminousCyan)

                            Divider()

                            HStack {
                                Text("云端网关")
                                    .font(.system(size: 13.5, weight: .medium))
                                Spacer()
                                TextField("ohmydive.dot.cc", text: $hostDraft)
                                    .textFieldStyle(.plain)
                                    .multilineTextAlignment(.trailing)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(DiveTheme.luminousCyan)
                                    .onSubmit { applyDrafts() }
                            }

                            Toggle("同步上传截帧到云端网关", isOn: $store.cloudConfig.uploadFramesToCloud)
                                .font(.system(size: 13, weight: .medium))
                                .toggleStyle(.switch)
                                .tint(DiveTheme.aquaGlow)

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
                                .toggleStyle(.switch)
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
        .onDisappear {
            applyDrafts()
        }
        .onChange(of: store.aiConfig) { _, newConfig in
            if baseURLDraft != newConfig.baseURL {
                baseURLDraft = newConfig.baseURL
            }
            if modelDraft != newConfig.model {
                modelDraft = newConfig.model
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

    private func applyDrafts() {
        let trimmedHost = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHost.isEmpty {
            store.cloudConfig.mqttHost = trimmedHost
            if let url = URL(string: "https://\(trimmedHost)") {
                store.cloudConfig.endpoint = url
            }
        }
        let trimmedBase = baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty {
            store.aiConfig.baseURL = trimmedBase
        }
        let trimmedModel = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            store.aiConfig.model = trimmedModel
        }
    }
}
