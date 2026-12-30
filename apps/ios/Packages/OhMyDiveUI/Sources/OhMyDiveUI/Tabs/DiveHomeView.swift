import OhMyDiveCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public struct DiveHomeView<ScreenShareAccessory: View>: View {
    @Bindable private var store: DiveSessionStore
    private let onOpenHardwareTab: () -> Void
    private let screenShareAccessory: () -> ScreenShareAccessory

    @State private var draftPrompt: String = ""

    public init(
        store: DiveSessionStore,
        onOpenHardwareTab: @escaping () -> Void,
        @ViewBuilder screenShareAccessory: @escaping () -> ScreenShareAccessory
    ) {
        self.store = store
        self.onOpenHardwareTab = onOpenHardwareTab
        self.screenShareAccessory = screenShareAccessory
    }

    public var body: some View {
        VStack(spacing: 0) {
            statusPillsStrip

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    liveStageCard

                    if store.mode == .hardware, store.hardwareStatus.isConnected, !store.calibration.passed {
                        HStack(spacing: 10) {
                            Image(systemName: "scope")
                                .foregroundStyle(DiveTheme.amberWarn)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("StopWatch 已连接 · 待靶心校准")
                                    .font(.system(size: 12, weight: .bold))
                                Text("点一次校准即可开启全自动跨 App 物理点击")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("一键校准") {
                                Task { await store.runCalibrationTap() }
                            }
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(DiveTheme.accentGradient, in: Capsule())
                            .buttonStyle(TactileScaleButtonStyle())
                        }
                        .diveCard(cornerRadius: 16, padding: 12)
                    }

                    if let approval = store.pendingApproval {
                        ApprovalBannerCard(approval: approval) { decision in
                            Task { await store.resolveApproval(decision) }
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    if store.activePlan == nil && store.messages.isEmpty {
                        bentoQuickGrid
                    } else {
                        conversationTimelineSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 14)
            }

            floatingComposerBar
        }
    }

    // MARK: - Top Status Pills

    private var statusPillsStrip: some View {
        HStack(spacing: 8) {
            Button {
                if store.screenMetrics.isBroadcasting {
                    store.requestStopScreenShare()
                } else {
                    _ = store.requestStartScreenShare()
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(store.screenMetrics.isBroadcasting ? DiveTheme.aquaGlow : Color.secondary.opacity(0.45))
                        .frame(width: 7.5, height: 7.5)
                        .shadow(color: store.screenMetrics.isBroadcasting ? DiveTheme.aquaGlow : .clear, radius: 5)
                    Text(store.screenMetrics.isBroadcasting ? "ScreenCaptureKit 直收中" : "未开启看屏")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6.5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(DiveTheme.cardStroke, lineWidth: 1))
            }
            .buttonStyle(TactileScaleButtonStyle())

            Button(action: onOpenHardwareTab) {
                HStack(spacing: 6) {
                    Image(systemName: modeIcon)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(modeTint)
                    Text(store.mode.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6.5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(modeTint.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(TactileScaleButtonStyle())

            Spacer()

            if store.isExecuting {
                Button {
                    Task { await store.emergencyStopAll() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "octagon.fill")
                            .font(.system(size: 10))
                        Text("急停")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6.5)
                    .background(DiveTheme.crimsonStop, in: Capsule())
                    .shadow(color: DiveTheme.crimsonStop.opacity(0.4), radius: 6, y: 2)
                }
                .buttonStyle(TactileScaleButtonStyle())
            } else if !store.messages.isEmpty || store.activePlan != nil {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        store.messages.removeAll()
                        store.activePlan = nil
                        store.pendingApproval = nil
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(7)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(TactileScaleButtonStyle())
                .accessibilityLabel("新对话")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - Flagship Live Sonar / Screen Stage Card

    private var liveStageCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(DiveTheme.heroGradient)

            // Subtle static sonar rings in backdrop (avoid 120Hz layout thrash & self-capture frame diff loops)
            Circle()
                .stroke(.white.opacity(0.14), lineWidth: 1)
                .frame(width: 170, height: 170)
                .offset(x: 110, y: -36)
            Circle()
                .stroke(.white.opacity(0.08), lineWidth: 1)
                .frame(width: 240, height: 240)
                .offset(x: 110, y: -36)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 13) {
                    ZStack {
                        if store.screenMetrics.isBroadcasting {
                            Circle()
                                .fill(DiveTheme.aquaGlow.opacity(0.28))
                                .frame(width: 64, height: 64)
                        }
                        if let frameImage = Self.decodePreviewImage(store.latestFrameJPEG) {
                            frameImage
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                                        .strokeBorder(DiveTheme.aquaGlow.opacity(0.8), lineWidth: 1.5)
                                )
                        } else {
                            OhMyDiveBrandIcon(size: 52, cornerRadius: 15)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(store.screenMetrics.isBroadcasting ? "实时看屏已就绪" : "深潜看屏助手")
                                .font(.system(size: 17, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            if store.screenMetrics.isBroadcasting {
                                Text("LIVE")
                                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(DiveTheme.aquaGlow, in: Capsule())
                                    .foregroundStyle(DiveTheme.abyssNight)
                            }
                            Text(store.hasAPIKey && store.aiConfig.enabled ? store.aiConfig.model : "端侧模式")
                                .font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.18), in: Capsule())
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                        }
                        Text(store.screenMetrics.isBroadcasting
                             ? "已发 \(store.screenMetrics.framesSent) 帧 / 跳过静止 \(store.screenMetrics.framesSkippedStatic) 帧 · OCR \(store.latestScreenText.count) 行"
                             : store.mode.subtitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Button {
                        if store.screenMetrics.isBroadcasting {
                            store.requestStopScreenShare()
                        } else {
                            _ = store.requestStartScreenShare()
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: store.screenMetrics.isBroadcasting ? "stop.circle.fill" : "dot.radiowaves.left.and.right")
                                .font(.system(size: 14, weight: .bold))
                            Text(store.screenMetrics.isBroadcasting ? "停止屏幕共享" : "开启屏幕共享")
                                .font(.system(size: 13.5, weight: .bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11.5)
                        .background(
                            store.screenMetrics.isBroadcasting
                                ? AnyShapeStyle(Color.black.opacity(0.32))
                                : AnyShapeStyle(Color.white),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                        )
                        .foregroundStyle(store.screenMetrics.isBroadcasting ? .white : DiveTheme.deepOcean)
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(.white.opacity(store.screenMetrics.isBroadcasting ? 0.3 : 0.8), lineWidth: 1)
                        )
                    }
                    .buttonStyle(TactileScaleButtonStyle())

                    screenShareAccessory()
                }
            }
            .padding(18)
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.45), .white.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: DiveTheme.royalBlue.opacity(0.34), radius: 18, y: 8)
    }

    // MARK: - 2x2 Bento Quick-Start Grid

    private var bentoQuickGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("高频场景")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(store.mode.supportsAutomatedInput ? "点击即自动演练" : "副驾分步引导")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 11), GridItem(.flexible(), spacing: 11)], spacing: 11) {
                BentoQuickTile(
                    icon: "doc.text.magnifyingglass",
                    gradient: DiveTheme.accentGradient,
                    title: "屏幕重点速读",
                    subtitle: "提炼结论与关键数字",
                    tag: "副驾可用"
                ) {
                    Task { await store.submitUserPrompt("总结当前屏幕里的核心结论") }
                }

                BentoQuickTile(
                    icon: "note.text.badge.plus",
                    gradient: DiveTheme.mintGradient,
                    title: "备忘录写清单",
                    subtitle: "自动打开并输入中文",
                    tag: store.mode.supportsAutomatedInput ? "可自动" : "副驾/硬件"
                ) {
                    Task { await store.submitUserPrompt("在备忘录新建“购物清单”，写入牛奶、鸡蛋、咖啡") }
                }

                BentoQuickTile(
                    icon: "cup.and.saucer.fill",
                    gradient: DiveTheme.amberGradient,
                    title: "外卖付款前停",
                    subtitle: "演练高危支付护栏",
                    tag: "高危拦截"
                ) {
                    Task { await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下等我确认") }
                }

                BentoQuickTile(
                    icon: "globe.asia.australia.fill",
                    gradient: LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                    title: "外语界面讲解",
                    subtitle: "看懂设置项并指路",
                    tag: "副驾可用"
                ) {
                    Task { await store.submitUserPrompt("翻译并讲解当前界面每个选项的作用") }
                }
            }
        }
    }

    // MARK: - Conversation & Plan Timeline

    private var conversationTimelineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.isPlanning {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DiveTheme.luminousCyan)
                    Text("正在用 \(store.hasAPIKey && store.aiConfig.enabled ? store.aiConfig.model : "端侧模型") 分析屏幕并规划步骤…")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DiveTheme.luminousCyan)
                }
                .diveCard(cornerRadius: 16, padding: 12)
            }

            if let plan = store.activePlan {
                TaskPlanCard(plan: plan)
            }

            if store.mode == .hardware, store.awaitingFreshObservation {
                HStack(spacing: 10) {
                    Image(systemName: "eye.trianglebadge.exclamationmark")
                        .foregroundStyle(DiveTheme.luminousCyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("单步执行完成 · 等待新画面")
                            .font(.system(size: 12, weight: .bold))
                        Text("硬件模式禁止同帧连点，确认新画面到达后点击继续重新观测规划")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("按新画面继续") {
                        Task { await store.resumeHardwareAfterFreshObservation() }
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DiveTheme.accentGradient, in: Capsule())
                    .buttonStyle(TactileScaleButtonStyle())
                }
                .diveCard(cornerRadius: 16, padding: 12)
            }

            if store.mode == .demo, store.demoCanvas.rippleSequence > 0 || store.demoCanvas.highlightPaymentButton {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles.tv.fill")
                        .foregroundStyle(DiveTheme.amberWarn)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.demoCanvas.currentScreenTitle)
                            .font(.system(size: 11.5, weight: .bold))
                        Text(store.demoCanvas.lastActionBadge)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("查看虚拟屏") {
                        onOpenHardwareTab()
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(DiveTheme.luminousCyan)
                    .buttonStyle(.plain)
                }
                .diveCard(cornerRadius: 16, padding: 12)
            }

            ForEach(store.messages) { msg in
                HStack {
                    if msg.role == .user { Spacer(minLength: 42) }
                    Text(msg.text)
                        .font(.system(size: 13.5))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(bubbleBackground(for: msg.role), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .foregroundStyle(msg.role == .user ? .white : .primary)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(msg.role == .user ? .white.opacity(0.22) : DiveTheme.cardStroke, lineWidth: 1)
                        )
                    if msg.role != .user { Spacer(minLength: 42) }
                }
            }
        }
    }

    // MARK: - Floating Glass Composer + Voice Waveform

    private var floatingComposerBar: some View {
        VStack(spacing: 6) {
            if store.isVoiceListening {
                HStack(spacing: 10) {
                    VoiceWaveformStrip()
                    Text(store.voiceTranscript.isEmpty ? "正在聆听你的语音指令…" : store.voiceTranscript)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DiveTheme.luminousCyan)
                        .lineLimit(2)
                    Spacer()
                    Button("发送") {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            store.stopVoiceInput(commitTranscript: true)
                        }
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(DiveTheme.aquaGlow)
                    .buttonStyle(.plain)

                    Button("取消") {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            store.stopVoiceInput(commitTranscript: false)
                        }
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(DiveTheme.crimsonStop)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(DiveTheme.luminousCyan.opacity(0.35), lineWidth: 1))
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 8) {
                TextField("告诉 OhMyDive 你想做什么…", text: $draftPrompt)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .padding(.leading, 8)
                    .onSubmit { sendDraft() }

                if !draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(action: sendDraft) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(DiveTheme.accentGradient, in: Circle())
                    }
                    .buttonStyle(TactileScaleButtonStyle())
                }

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        store.toggleVoiceInput()
                    }
                } label: {
                    Image(systemName: store.isVoiceListening ? "waveform" : "mic.fill")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(
                            store.isVoiceListening
                                ? AnyShapeStyle(DiveTheme.crimsonStop)
                                : AnyShapeStyle(DiveTheme.accentGradient),
                            in: Circle()
                        )
                        .shadow(color: (store.isVoiceListening ? DiveTheme.crimsonStop : DiveTheme.electricBlue).opacity(0.4), radius: 6, y: 2)
                }
                .buttonStyle(TactileScaleButtonStyle())
                .accessibilityLabel("语音对话")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.35), DiveTheme.cardStroke],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    private var modeIcon: String {
        switch store.mode {
        case .copilot: return "eye.fill"
        case .hardware: return "applewatch"
        case .demo: return "wand.and.stars"
        }
    }

    private var modeTint: Color {
        switch store.mode {
        case .copilot: return DiveTheme.luminousCyan
        case .hardware: return DiveTheme.aquaGlow
        case .demo: return DiveTheme.amberWarn
        }
    }

    private func bubbleBackground(for role: ChatEntry.Role) -> AnyShapeStyle {
        switch role {
        case .user: return AnyShapeStyle(DiveTheme.accentGradient)
        case .assistant: return AnyShapeStyle(.regularMaterial)
        case .system: return AnyShapeStyle(DiveTheme.amberWarn.opacity(0.14))
        }
    }

    private func sendDraft() {
        let text = draftPrompt
        draftPrompt = ""
        Task { await store.submitUserPrompt(text) }
    }

    private static func decodePreviewImage(_ data: Data?) -> Image? {
        guard let data, !data.isEmpty else { return nil }
        #if canImport(UIKit)
        guard let ui = UIImage(data: data) else { return nil }
        return Image(uiImage: ui)
        #elseif canImport(AppKit)
        guard let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
        #else
        return nil
        #endif
    }
}

private struct BentoQuickTile: View {
    let icon: String
    let gradient: LinearGradient
    let title: String
    let subtitle: String
    let tag: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(gradient)
                            .frame(width: 34, height: 34)
                        Image(systemName: icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Text(tag)
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(DiveTheme.surfaceBackground, in: Capsule())
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .diveCard(cornerRadius: 18, padding: 13)
        }
        .buttonStyle(TactileScaleButtonStyle())
    }
}

public struct TaskPlanCard: View {
    let plan: TaskPlan

    public init(plan: TaskPlan) {
        self.plan = plan
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: plan.isFinished ? "checkmark.seal.fill" : "bolt.circle.fill")
                        .foregroundStyle(plan.isFinished ? DiveTheme.aquaGlow : DiveTheme.luminousCyan)
                    Text(plan.title)
                        .font(.system(size: 14, weight: .bold))
                }
                Spacer()
                Text("\(plan.completedCount)/\(plan.steps.count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DiveTheme.electricBlue.opacity(0.16), in: Capsule())
                    .foregroundStyle(DiveTheme.luminousCyan)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { idx, step in
                    HStack(alignment: .top, spacing: 11) {
                        VStack(spacing: 0) {
                            stepNode(for: step.state)
                            if idx < plan.steps.count - 1 {
                                Rectangle()
                                    .fill(step.state == .done ? DiveTheme.aquaGlow.opacity(0.55) : DiveTheme.cardStroke)
                                    .frame(width: 2, height: 24)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(step.title)
                                    .font(.system(size: 12.8, weight: .semibold))
                                if let ms = step.latencyMs {
                                    Text("\(ms)ms")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(DiveTheme.aquaGlow)
                                }
                            }
                            Text(step.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.bottom, idx < plan.steps.count - 1 ? 8 : 0)
                        }
                        Spacer()
                    }
                }
            }
        }
        .diveCard(cornerRadius: 20, padding: 15)
    }

    @ViewBuilder
    private func stepNode(for state: StepState) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(DiveTheme.aquaGlow)
        case .running:
            Image(systemName: "circle.dotted.circle")
                .font(.system(size: 16))
                .foregroundStyle(DiveTheme.luminousCyan)
        case .waitingApproval:
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 16))
                .foregroundStyle(DiveTheme.amberWarn)
        case .cancelled:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(DiveTheme.crimsonStop)
        case .pending:
            Circle()
                .strokeBorder(DiveTheme.cardStroke, lineWidth: 1.5)
                .frame(width: 15, height: 15)
        }
    }
}

public struct ApprovalBannerCard: View {
    let approval: ApprovalRequest
    let onDecide: (ApprovalDecision) -> Void

    public init(approval: ApprovalRequest, onDecide: @escaping (ApprovalDecision) -> Void) {
        self.approval = approval
        self.onDecide = onDecide
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DiveTheme.amberGradient)
                        .frame(width: 32, height: 32)
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("高危拦截 · \(approval.category.title)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(DiveTheme.amberWarn)
                    Text("\(approval.appName) · 「\(approval.actionSummary)」")
                        .font(.system(size: 12, weight: .semibold))
                }
                Spacer()
            }

            Text(approval.reason)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    onDecide(.allowOnce)
                } label: {
                    Text("允许这一步")
                        .font(.system(size: 12, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(DiveTheme.amberGradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(TactileScaleButtonStyle())

                Button {
                    onDecide(.userTakeover)
                } label: {
                    Text("我来接手")
                        .font(.system(size: 12, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(DiveTheme.cardStroke, lineWidth: 1))
                }
                .buttonStyle(TactileScaleButtonStyle())

                Button {
                    onDecide(.denyAndStop)
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DiveTheme.crimsonStop)
                        .frame(width: 38, height: 34)
                        .background(DiveTheme.crimsonStop.opacity(0.15), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(TactileScaleButtonStyle())
            }
        }
        .padding(15)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(DiveTheme.amberWarn.opacity(0.11))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial.opacity(0.4)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(DiveTheme.amberWarn.opacity(0.55), lineWidth: 1.2)
        )
        .shadow(color: DiveTheme.amberWarn.opacity(0.18), radius: 14, y: 5)
    }
}
