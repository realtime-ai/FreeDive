import LiveHarness
import SwiftUI
import DiveCore

struct CommandPanel: View {
    @ObservedObject var session: SkyDiveSession
    @ObservedObject private var phone: PhoneSession
    @ObservedObject private var voiceModel: Conversation
    @ObservedObject private var hotwords = HotwordStore.shared
    let dragController: PanelDragController
    let resize: (CGSize) -> Void
    @FocusState private var inputFocused: Bool
    @FocusState private var followUpFocused: Bool
    @State private var traceFeedback: String?
    @State private var showHotwordsPopover = false
    @State private var apiKeyDraft = ""
    @State private var apiKeyFeedback: String?
    @State private var compactIslandHovering = false

    @MainActor
    init(
        session: SkyDiveSession,
        dragController: PanelDragController? = nil,
        resize: @escaping (CGSize) -> Void
    ) {
        self.session = session
        self._phone = ObservedObject(wrappedValue: session.phone)
        self._voiceModel = ObservedObject(wrappedValue: session.voice.model)
        self.dragController = dragController ?? PanelDragController()
        self.resize = resize
    }

    private let brandBlue = Color(red: 0.12, green: 0.40, blue: 0.94)
    private let brandCyan = Color(red: 0.24, green: 0.80, blue: 1.0)
    private var st: TaskSessionState { session.state }

    private var showPermissionCard: Bool { st.phase == .idle && session.shouldShowPermissionCard }
    private var showRestartBanner: Bool { st.phase == .idle && session.shouldShowRestartBanner }
    private var showPhoneStrip: Bool { st.phase == .idle && session.target == .phone && !session.showSettings }

    private var panelSize: CGSize {
        var size = baseSize
        if session.voiceActive && !session.compact { size.height += 50 }
        return size
    }

    private var isCompactResultCapsule: Bool {
        session.compact && session.compactResultVisible && st.hasResult
    }

    private var compactVoiceCaption: String {
        voiceModel.caption.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showVoiceInCompactIsland: Bool {
        session.voiceActive || session.inCall
    }

    private var compactIslandWidth: CGFloat {
        (showVoiceInCompactIsland && (!compactVoiceCaption.isEmpty || session.isWorking)) ? 374 : 286
    }

    private var voiceBannerText: String? {
        if let failure = voiceModel.failure, !failure.isEmpty { return failure }
        if let notice = voiceModel.notice, !notice.isEmpty { return notice }
        return nil
    }

    private var baseSize: CGSize {
        if isCompactResultCapsule { return CGSize(width: 456, height: 52) }
        if session.compact { return CGSize(width: compactIslandWidth, height: 44) }
        if session.showSettings { return CGSize(width: 560, height: 668) }
        let voiceBannerExtra: CGFloat = (voiceBannerText != nil) ? 54 : 0
        if st.phase == .confirming { return CGSize(width: 560, height: 446 + voiceBannerExtra) }
        if st.phase != .idle {
            var h: CGFloat = 356 + voiceBannerExtra
            if session.conversationTurns.count > 1 { h += 28 }
            if st.plan != nil { h += 38 }
            if let board = st.progressBoard, (board.completedCount > 0 || !board.openIssues.isEmpty) { h += 34 }
            if st.timing.steps > 0 { h += 22 }
            if session.showHistory { h += 152 }
            return CGSize(width: 560, height: h)
        }
        if showPermissionCard { return CGSize(width: 560, height: 478 + voiceBannerExtra) }
        if showRestartBanner { return CGSize(width: 560, height: 432 + voiceBannerExtra) }
        if showPhoneStrip { return CGSize(width: 560, height: 378 + voiceBannerExtra) }
        return CGSize(width: 560, height: 336 + voiceBannerExtra)
    }

    var body: some View {
        Group {
            if session.compact {
                compactIsland
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    headerBar
                    if session.voiceActive { CallStrip(model: voiceModel) }
                    if !session.showSettings, let err = voiceBannerText {
                        voiceErrorBanner(err)
                    }
                    if session.showSettings {
                        settingsPanel
                    } else if st.phase == .idle {
                        if showPermissionCard || showRestartBanner {
                            permissionOnboardingCard
                        } else if showPhoneStrip {
                            phoneStatusStrip
                        }
                        composerView
                    } else {
                        activeTaskView
                    }
                    Spacer(minLength: 0)
                    footerBar
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
                .background(PanelBackground())
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(alignment: .top) {
                    PanelTopGrabBar(dragController: dragController)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.32), brandBlue.opacity(0.22), .white.opacity(0.08)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            }
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .onChange(of: panelSize, initial: true) { _, newSize in
            resize(newSize)
        }
        .onChange(of: session.compact) { _, folded in
            if !folded && !session.showSettings {
                if st.phase == .idle {
                    inputFocused = true
                } else {
                    followUpFocused = true
                }
                session.warmupNetwork()
            }
        }
        .onChange(of: inputFocused) { _, focused in
            if focused {
                session.warmupNetwork()
            }
        }
        .onAppear {
            inputFocused = true
            session.warmupNetwork()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            session.refreshPermissions()
            session.warmupNetwork()
        }
        .onExitCommand {
            if session.isWorking {
                session.stop()
            } else if session.showSettings {
                session.showSettings = false
            } else {
                session.compact = true
            }
        }
    }

    // MARK: - Header

    private var logoBadge: some View {
        Image(nsImage: OhMyDiveBrand.appIconNSImage)
            .interpolation(.high)
            .resizable()
            .frame(width: 32, height: 32)
            .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(.white.opacity(0.28), lineWidth: 0.7)
            )
            .shadow(color: brandBlue.opacity(0.35), radius: 5, y: 2)
    }

    private var statusPillColor: Color {
        if session.isWorking { return phone.agentIsWaiting && session.target == .phone ? .orange : phaseColor }
        if session.target == .phone {
            if phone.status.canTouch { return .green }
            if phone.status.hasPicture || phone.status.capture == .reconnecting || phone.status.device != nil { return .orange }
            return Color.secondary.opacity(0.55)
        }
        if session.inCall { return Color.green }
        if session.voiceActive { return brandBlue }
        return Color.secondary.opacity(0.55)
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusPillColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle((session.isWorking || session.target == .phone) ? statusPillColor : .secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(((session.isWorking || session.target == .phone) ? statusPillColor : Color.primary).opacity(0.08), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusText: String {
        if session.isWorking {
            if session.target == .phone && phone.agentIsWaiting { return "人工接管" }
            return phaseLabel
        }
        if session.target == .phone { return phone.status.shortBadge }
        if session.voiceActive { return session.voice.model.state }
        if !session.missingPermissions.isEmpty { return "待授权 \(session.missingPermissions.count) 项" }
        return "就绪"
    }

    private var compactIsland: some View {
        Group {
            if isCompactResultCapsule {
                CompactResultCapsuleView(
                    phase: st.phase,
                    message: st.message,
                    subtitle: compactResultSubtitle,
                    dragController: dragController,
                    onExpand: { session.expandCompactResult() },
                    onDismiss: { session.dismissCompactResult(resetState: true) }
                )
                .onHover { session.setCompactResultHovering($0 || dragController.isDragging) }
            } else {
                let voiceCaption = compactVoiceCaption
                let showVoiceInIsland = showVoiceInCompactIsland
                let islandPrimaryText: String = {
                    if showVoiceInIsland && !voiceCaption.isEmpty {
                        return voiceCaption
                    }
                    if session.isWorking {
                        let prefix = session.target == .phone ? "iPhone · " : ""
                        return showVoiceInIsland && voiceModel.listening
                            ? "\(prefix)\(phaseLabel) · 正在听你说…"
                            : "\(prefix)\(phaseLabel)"
                    }
                    if session.inCall {
                        return voiceModel.state
                    }
                    if session.target == .phone {
                        return "iPhone · \(phone.status.shortBadge)"
                    }
                    return "OhMyDive"
                }()
                let islandWidth = compactIslandWidth

                HStack(spacing: 9) {
                    HStack(spacing: 8) {
                        CompactDragGrip(highlighted: compactIslandHovering)
                        logoBadge
                            .frame(width: 24, height: 24)
                            .scaleEffect(0.8)
                        if showVoiceInIsland {
                            Circle()
                                .fill(voiceModel.muted ? Color.orange : Color.green)
                                .frame(width: 7, height: 7)
                        }
                        Text(islandPrimaryText)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.head)
                        if showVoiceInIsland && !voiceModel.speculativeStatus.isEmpty {
                            Text(voiceModel.speculativeStatus)
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(brandCyan.opacity(0.22), in: Capsule())
                                .foregroundStyle(brandCyan)
                        }
                        Spacer(minLength: 4)
                        if session.isWorking || session.inCall {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        } else {
                            Text(session.shortcutRegistered ? "⌥⇧Space" : "展开")
                                .font(.system(size: 11.5, weight: .medium))
                                .opacity(0.78)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .overlay {
                        PanelDragSurface(
                            dragController: dragController,
                            showsGrabCursor: true,
                            accessibilityButtonLabel: "展开 OhMyDive",
                            onClick: { dragController.toggleCompact() },
                            onHoverChanged: { compactIslandHovering = $0 }
                        )
                    }
                    .help("点按展开，按住拖动可自由移动，拖到顶部灵动岛附近自动隐藏")

                    if session.isWorking {
                        stopButton
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.leading, 12)
                .padding(.trailing, session.isWorking ? 9 : 14)
                .frame(width: islandWidth, height: 44)
                .background(
                    LinearGradient(colors: [Color(red: 0.07, green: 0.08, blue: 0.13).opacity(0.96), Color.black.opacity(0.94)],
                                   startPoint: .top, endPoint: .bottom),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.8))
            }
        }
    }

    private var compactResultSubtitle: String {
        var parts = [phaseLabel]
        if st.timing.totalMs > 0 {
            let secs = String(format: "%.1fs", Double(st.timing.totalMs) / 1000.0)
            parts.append(secs)
        }
        return parts.joined(separator: " · ")
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                logoBadge
                VStack(alignment: .leading, spacing: 0) {
                    Text("OhMyDive")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .lineLimit(1)
                    Text(session.target == .phone ? "iPhone 助手" : "桌面助手")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(session.target == .phone ? brandBlue : .secondary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                statusPill
                    .padding(.leading, 2)
                Spacer(minLength: 4)
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
            .overlay {
                PanelDragSurface(
                    dragController: dragController,
                    showsGrabCursor: true,
                    onDoubleClick: { dragController.resetPosition() }
                )
            }
            .help("按住拖动悬浮窗，拖到顶部灵动岛附近自动隐藏，双击或右键可回到顶部居中")
            if !session.isWorking {
                HStack(spacing: 6) {
                    windowPickerMenu
                    if session.target == .mac {
                        targetQuickToggleButton
                    }
                }
                Button {
                    session.showSettings.toggle()
                    if session.showSettings {
                        session.refreshPermissions()
                        session.refreshMemory()
                        session.refreshAPIKeyStatus()
                        apiKeyFeedback = nil
                    }
                } label: {
                    Image(systemName: session.showSettings ? "xmark" : "gearshape")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 28)
                        .background(session.showSettings ? brandBlue.opacity(0.16) : Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")
                .help("模型、权限与 8 FPS 阈值设置")
            }
            Button { session.compact = true } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 30, height: 28)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起")
            .help("收起为悬浮胶囊（⌥⇧Space）")
        }
    }

    private var windowPickerMenu: some View {
        Menu {
            Section("操作对象") {
                Button {
                    session.target = .phone
                } label: {
                    Label("操作 iPhone", systemImage: session.target == .phone ? "checkmark" : "iphone")
                }
                .disabled(session.isWorking)
                if session.target == .phone {
                    Button {
                        session.focusPhoneWindow()
                    } label: {
                        Label("显示 iPhone 窗口", systemImage: "rectangle.portrait.on.rectangle.portrait")
                    }
                    Button {
                        session.target = .mac
                    } label: {
                        Label("回到操作 Mac", systemImage: "macwindow")
                    }
                    .disabled(session.isWorking)
                }
            }
            if session.target != .phone {
                Divider()
                macScopeItems
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: scopeIcon)
                    .font(.system(size: 11, weight: .semibold))
                Text(session.selectedWindowLabel)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(session.target == .phone ? brandBlue : .primary)
            .frame(maxWidth: session.target == .phone ? 156 : 112)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            session.target == .phone ? brandBlue.opacity(0.13) : Color.primary.opacity(0.06),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                session.target == .phone ? brandBlue.opacity(0.28) : Color.clear,
                lineWidth: 0.8
            )
        )
        .onTapGesture { session.refreshWindows() }
        .help("选择操作对象：iPhone、跟随前台的 Mac 窗口、单块显示器或单个窗口")
    }

    /// Direct one-click Mac ↔ iPhone toggle right in the top bar so iPhone mode is immediately discoverable.
    private var targetQuickToggleButton: some View {
        let toPhone = (session.target == .mac)
        return Button {
            session.target = toPhone ? .phone : .mac
        } label: {
            HStack(spacing: 4) {
                Image(systemName: toPhone ? "iphone" : "macwindow")
                    .font(.system(size: 11, weight: .semibold))
                Text(toPhone ? "iPhone" : "Mac")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(toPhone ? brandBlue : .secondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                toPhone ? brandBlue.opacity(0.11) : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    toPhone ? brandBlue.opacity(0.28) : Color.clear,
                    lineWidth: 0.8
                )
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(toPhone ? "切换到操作 iPhone" : "切换回操作 Mac")
        .help(toPhone ? "一键切换到操作 USB 连接的 iPhone" : "关闭 iPhone 窗口并回到操作 Mac")
    }

    private var scopeIcon: String {
        if session.target == .phone { return "iphone" }
        if session.captureScope.lockedDisplayID != nil { return "display" }
        return session.availableDisplays.count > 1 && session.captureScope == .auto ? "display.2" : "macwindow"
    }

    private var macScopeItems: some View {
        Group {
            Button {
                session.captureScope = .auto
            } label: {
                Label("自动跟随前台（多屏自动切换）", systemImage: session.captureScope == .auto ? "checkmark" : "display.2")
            }
            if !session.availableDisplays.isEmpty {
                Divider()
                Section("锁定显示器") {
                    ForEach(session.availableDisplays) { disp in
                        Button {
                            session.captureScope = .display(disp.id)
                        } label: {
                            if session.captureScope == .display(disp.id) {
                                Label(disp.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(disp.displayLabel)
                            }
                        }
                    }
                }
            }
            Divider()
            if session.availableWindows.isEmpty {
                Button("刷新屏幕与窗口列表") { session.refreshWindows() }
            } else {
                Section("锁定单个窗口") {
                    ForEach(session.availableWindows) { win in
                        Button {
                            session.captureScope = .window(win.id)
                        } label: {
                            if session.captureScope == .window(win.id) {
                                Label(win.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(win.displayLabel)
                            }
                        }
                    }
                }
                Divider()
                Button("刷新列表") { session.refreshWindows() }
            }
        }
    }

    // MARK: - Idle

    private var modeSwitch: some View {
        HStack(spacing: 6) {
            modeButton(.act, icon: "bolt.fill", hint: session.target == .phone ? "由助手操作 iPhone" : "由助手操作电脑")
            modeButton(.guide, icon: "cursorarrow.rays", hint: "我来操作，逐步提示")
        }
        .padding(4)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func modeButton(_ target: AgentMode, icon: String, hint: String) -> some View {
        let active = session.mode == target
        return Button { session.mode = target } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(target.rawValue)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(hint)
                        .font(.system(size: 10.5, weight: .medium))
                        .opacity(0.72)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(active ? brandBlue : .secondary)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(
                active ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10.5, style: .continuous)
            )
            .shadow(color: .black.opacity(active ? 0.08 : 0), radius: 3, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(active ? "已选择" : "未选择")
    }

    private var composerView: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField(session.target == .phone ? "想在 iPhone 上做什么？" : "想在电脑上做什么？", text: $session.promptText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 18, weight: .medium))
                        .focused($inputFocused)
                        .onSubmit { session.submit() }
                        .accessibilityLabel("任务指令")
                    if !session.promptText.isEmpty {
                        Button { session.promptText = ""; inputFocused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain).accessibilityLabel("清空指令")
                    }
                }.padding(.horizontal, 6).frame(height: 32)
                HStack(spacing: 10) {
                modeSwitch
                Button { session.voice.quickCall() } label: {
                    Group {
                        if session.voiceActive && !session.inCall {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: session.inCall ? "mic.fill" : "mic")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(session.inCall ? Color.white : Color.secondary)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .background(session.inCall ? Color.green : (session.voiceActive ? brandBlue.opacity(0.16) : Color.primary.opacity(0.07)), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("语音快捷开始")
                .help(session.inCall ? "语音输入中（说完自动执行）· 点击结束" : (session.voiceActive ? "正在开启语音 · 点击取消" : "语音输入（说完直接触发 OhMyDive 执行）"))

                Button(action: session.submit) {
                    Label(session.mode == .act ? "开始执行" : "开始指引", systemImage: "arrow.up.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 102, height: 40)
                        .background(brandBlue.gradient, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .opacity(session.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                .disabled(session.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("按回车开始")
                }
            }
            .padding(12)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        inputFocused ? brandBlue.opacity(0.75) : Color.primary.opacity(0.13),
                        lineWidth: inputFocused ? 1.6 : 1.1
                    )
            )
            .shadow(color: brandBlue.opacity(inputFocused ? 0.14 : 0), radius: 8)

            HStack(spacing: 7) {
                Text("试试").font(.caption).foregroundStyle(.secondary)
                if session.target == .phone {
                    if session.mode == .act {
                        quickChip("查看电量", icon: "battery.75percent", command: "打开设置，查看电池健康")
                        quickChip("设个闹钟", icon: "alarm", command: "在时钟里设一个明天早上 7:30 的闹钟")
                        quickChip("查天气", icon: "cloud.sun", command: "打开天气，告诉我明天要不要带伞")
                    } else {
                        quickChip("打开深色模式", icon: "moon", command: "教我打开深色模式")
                        quickChip("清理空间", icon: "internaldrive", command: "带我看看哪些 App 占的空间最多")
                    }
                } else if session.mode == .act {
                    quickChip("打开计算器", icon: "plus.forwardslash.minus", command: "打开计算器")
                    quickChip("白板画马", icon: "scribble.variable", command: "打开 Excalidraw 白板，画一匹马")
                    quickChip("查看存储空间", icon: "internaldrive", command: "打开系统设置，查看剩余存储空间")
                } else {
                    quickChip("连接蓝牙", icon: "headphones", command: "教我如何连接蓝牙耳机")
                    quickChip("调整显示器", icon: "display", command: "带我调整显示器分辨率")
                    quickChip("查找下载项", icon: "folder", command: "教我在访达中找到下载文件夹")
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func quickChip(_ title: String, icon: String, command: String) -> some View {
        Button {
            session.promptText = command
            inputFocused = true
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 27)
                .background(Color.primary.opacity(0.055), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(command)
    }

    // MARK: - Active task

    private enum TraceCopyMode { case currentRun, recentAll, fullLegacy }

    private func copyTrace(_ mode: TraceCopyMode) {
        switch mode {
        case .currentRun:
            traceFeedback = session.copyAITrace() ? "已复制" : "日志不可用"
        case .recentAll:
            traceFeedback = session.copyRecentAITrace() ? "已复制" : "暂无日志"
        case .fullLegacy:
            session.copyExecutionTrace()
            traceFeedback = "已复制"
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            traceFeedback = nil
        }
    }

    private var phoneStatusStrip: some View {
        let summary = phone.status.panelSummary
        let accent: Color = phone.status.canTouch ? .green : (phone.status.hasPicture ? .orange : brandBlue)
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(accent.opacity(0.14))
                    .frame(width: 32, height: 32)
                Image(systemName: phone.status.canTouch ? "iphone.radiowaves.left.and.right" : "iphone")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(summary.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(summary.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            phoneStripActions
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(accent.opacity(0.075), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(accent.opacity(0.22), lineWidth: 0.9)
        )
    }

    @ViewBuilder
    private var phoneStripActions: some View {
        switch phone.status.card {
        case .allowCamera:
            Button("打开设置") { phone.openCameraSettings() }
                .buttonStyle(.borderedProminent)
                .tint(brandBlue)
                .controlSize(.small)
        case .installImage(let replace):
            Button("安装支持文件") { phone.installImage(replace: replace) }
                .buttonStyle(.borderedProminent)
                .tint(brandBlue)
                .controlSize(.small)
        case .installingImage:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("安装中").font(.caption).foregroundStyle(.secondary)
            }
        case .developerMode:
            Button("重新检测") { phone.tryAgain() }
                .buttonStyle(.borderedProminent)
                .tint(brandBlue)
                .controlSize(.small)
        case .needsXcode, .imageFailed, .busy, .touchFailed:
            HStack(spacing: 6) {
                if phone.status.hasPicture && session.mode == .act {
                    Button("用指引") { session.mode = .guide }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("查看窗口") { session.focusPhoneWindow() }
                    .buttonStyle(.borderedProminent)
                    .tint(brandBlue)
                    .controlSize(.small)
            }
        default:
            HStack(spacing: 6) {
                Button("查看窗口") { session.focusPhoneWindow() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("回 Mac") { session.target = .mac }
                    .font(.caption)
                    .buttonStyle(.link)
            }
        }
    }

    private var activeTaskView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                if session.isWorking && st.phase != .guiding && st.phase != .confirming {
                    ProgressView().controlSize(.small)
                }
                Text(phaseLabel)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(phaseColor)
                if session.target == .phone {
                    Label(phone.agentIsWaiting ? "人工接管中" : "iPhone", systemImage: phone.agentIsWaiting ? "hand.raised.fill" : "iphone")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((phone.agentIsWaiting ? Color.orange : brandBlue).opacity(0.14), in: Capsule())
                        .foregroundStyle(phone.agentIsWaiting ? Color.orange : brandBlue)
                }
                if let path = st.lastPath {
                    Text(path.rawValue)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(pathBadgeColor(path).opacity(0.14), in: Capsule())
                        .foregroundStyle(pathBadgeColor(path))
                }
                if st.slowReflecting {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("后台校验中")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.purple.opacity(0.14), in: Capsule())
                    .foregroundStyle(.purple)
                }
                Spacer()
                if session.target == .phone {
                    Button {
                        session.focusPhoneWindow()
                    } label: {
                        Label("手机窗口", systemImage: "iphone")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("将 iPhone 实时画面窗口置前")
                }
                if session.isWorking { stopButton }
            }
            Label(session.taskTitle, systemImage: st.hasResult ? (st.phase == .completed ? "checkmark.circle.fill" : "exclamationmark.circle") : "scope")
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 38)
                .background(phaseColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                .help(session.taskTitle)

            if let plan = st.plan, !plan.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "brain.head.profile")
                        .font(.caption)
                        .foregroundStyle(.purple)
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            }

            if let board = st.progressBoard, (board.completedCount > 0 || !board.openIssues.isEmpty) {
                HStack(spacing: 6) {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(brandBlue)
                    Text(board.compactBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(brandBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            Text(st.message)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if st.timing.steps > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(st.timing.summaryLine)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if st.timing.avgDecideMs > 0 {
                        Text("决策均 \(st.timing.avgDecideMs)ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let confirmation = st.pendingConfirmation {
                VStack(alignment: .leading, spacing: 8) {
                    Label("待确认操作：\(confirmation.targetLabel)", systemImage: "exclamationmark.shield.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.red)
                    HStack(spacing: 8) {
                        Button("允许本次操作") { session.approvePendingAction() }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                        Button("取消并停止") { session.rejectPendingAction() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            }

            if session.showHistory {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(st.history) { item in
                            HStack(alignment: .top, spacing: 6) {
                                Text("#\(item.index)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.summary).font(.callout)
                                    if !item.thought.isEmpty && item.thought != item.summary {
                                        Text(item.thought).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if let path = item.path {
                                    Text(path.rawValue).font(.caption2).foregroundStyle(.secondary)
                                }
                                if let ms = item.latencyMs, ms > 0 {
                                    Text("\(ms)ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                if let w = item.waitMs, let e = item.executeMs, (w > 0 || e > 0) {
                                    Text("等\(w)/执\(e)ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(maxHeight: 136)
                .padding(8)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

            if session.conversationTurns.count > 1 {
                HStack(spacing: 6) {
                    let current = session.conversationTurns.last
                    Text("第 \(current?.index ?? session.conversationTurns.count) 轮 · \(current?.kind.badgeText ?? "续接")")
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((current?.kind == .steer ? Color.orange : brandBlue).opacity(0.14), in: Capsule())
                        .foregroundStyle(current?.kind == .steer ? Color.orange : brandBlue)
                    if let prev = session.conversationTurns.dropLast().last {
                        Text("上轮：\(prev.goal)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
            }

            HStack(spacing: 8) {
                TextField(
                    session.isWorking
                        ? "中途修改任务，回车立即停掉当前任务并切换…"
                        : "继续追问或补充下一步…（保留上下文，回车执行）",
                    text: $session.followUpText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .medium))
                .focused($followUpFocused)
                .onSubmit { session.submitFollowUp() }
                .accessibilityLabel("中途修改或继续追问")

                Button { session.voice.quickCall() } label: {
                    Image(systemName: session.inCall ? "mic.fill" : "mic")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(session.inCall ? Color.white : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(session.inCall ? Color.green : Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help(session.isWorking ? "语音中途打断并修改任务" : "语音继续下一轮指令")

                Button(action: session.submitFollowUp) {
                    Label(session.isWorking ? "切换" : "继续", systemImage: session.isWorking ? "arrow.triangle.2.circlepath" : "arrow.up.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background((session.isWorking ? Color.orange : brandBlue).gradient, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .opacity(session.followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                .disabled(session.followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(session.isWorking ? "立即取消当前正在跑的任务和 LLM 请求，改执行新指令" : "携带前文上下文继续下一轮任务")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        followUpFocused
                            ? (session.isWorking ? Color.orange.opacity(0.8) : brandBlue.opacity(0.75))
                            : Color.primary.opacity(0.12),
                        lineWidth: followUpFocused ? 1.4 : 1.0
                    )
            )

            HStack(spacing: 8) {
                if st.phase == .guiding {
                    Button("已完成，下一步") { session.advanceGuideStep() }
                        .buttonStyle(.borderedProminent)
                }
                if !st.history.isEmpty {
                    Button(session.showHistory ? "收起轨迹" : "执行轨迹 · \(st.history.count)") {
                        session.showHistory.toggle()
                    }
                }
                Menu {
                    Button("复制本次任务 AI 日志（脱敏 JSONL）") { copyTrace(.currentRun) }
                    Button("复制总体 AI 日志（最近 200 行）") { copyTrace(.recentAll) }
                    Button("复制完整轨迹（可能含隐私）") { copyTrace(.fullLegacy) }
                    Divider()
                    Button("在访达中显示日志文件") { session.revealAITraceInFinder() }
                } label: {
                    Label(traceFeedback ?? "复制 AI 日志", systemImage: "doc.on.doc")
                } primaryAction: {
                    copyTrace(.currentRun)
                }
                .fixedSize()
                .help("默认复制本次任务的结构化 JSONL 日志（带时间戳）。展开菜单可复制总体日志或打开日志文件。")
                if st.hasResult {
                    Spacer()
                    if st.phase == .suspended {
                        Button("继续执行") {
                            session.resumeSuspendedTask()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                    Button(st.phase == .completed ? "编辑原指令" : "编辑重试") {
                        session.resetToComposer(clearText: false)
                        inputFocused = true
                    }
                    Button("新对话") {
                        session.startNewConversation()
                        inputFocused = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: - Settings

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("模型与系统设置")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("决策策略").font(.callout.weight(.medium))
                    Spacer()
                    Picker("决策策略", selection: $session.decisionMode) {
                        ForEach(DecisionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                HStack {
                    Text("后台双帧校验").font(.callout.weight(.medium))
                    Spacer()
                    Picker("后台双帧校验", selection: $session.reflectMode) {
                        ForEach(ReflectMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                HStack {
                    Text("8 FPS 画面变化阈值：\(String(format: "%.1f%%", session.changeThresholdPercent))")
                        .font(.callout)
                        .monospacedDigit()
                    Spacer()
                    Slider(value: $session.changeThresholdPercent, in: 1.0...10.0, step: 0.5)
                        .frame(width: 180)
                }
                Text("仅当屏幕变化超过该比例时送给快决策；后台轻量非思考校验并发对比前后两帧。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                Toggle("任务完成轻提示音", isOn: $session.playCompletionSound)
                    .toggleStyle(.switch)
                    .font(.callout.weight(.medium))
                Spacer()
                Text("完成或中断时轻声提醒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                Toggle("本机 Computer Memory", isOn: $session.useComputerMemory)
                    .toggleStyle(.switch)
                    .font(.callout.weight(.medium))
                Spacer()
                Text("已记 \(session.memoryCount) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("清空", role: .destructive) { session.clearMemory() }
                    .font(.caption)
                    .disabled(session.memoryCount == 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    ForEach(PermissionNeed.allCases) { need in
                        permissionBadge(need, granted: session.isGranted(need))
                    }
                    Spacer()
                    Button("刷新状态") { session.refreshPermissions() }
                        .font(.caption)
                }
                HStack(spacing: 8) {
                    DraggableAppBadge(
                        appURL: session.draggableAppURL,
                        style: .compact,
                        onDragStarted: { session.handlePermissionDragStarted() },
                        onDragFinished: { session.handlePermissionDragEnded(succeeded: $0) },
                        onTap: { session.handlePermissionTileTap() }
                    )
                    Button("访达显示") { session.revealAppInFinder() }
                        .font(.caption)
                        .buttonStyle(.link)
                    Spacer(minLength: 4)
                    if session.shouldOfferPostDragRestart {
                        Button("重启生效") { session.restartApp() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                }
                if let hint = session.permissionDragHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(session.hasAPIKey ? .green : .orange)
                    Text("DeepSeek API Key").font(.callout.weight(.medium))
                    Text(session.apiKeyStatusText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((session.hasAPIKey ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                        .foregroundStyle(session.hasAPIKey ? .green : .orange)
                    Spacer()
                    if session.hasLocalSavedAPIKey {
                        Button("清除本机 Key", role: .destructive) {
                            session.clearSavedAPIKey()
                            apiKeyDraft = ""
                            apiKeyFeedback = "已清除本机保存的 Key"
                        }
                        .font(.caption)
                    }
                }
                HStack(spacing: 8) {
                    SecureField("粘贴 sk-...（仅保存在本机用户目录，不进代码仓库）", text: $apiKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit { commitAPIKeyDraft() }
                    Button("保存") { commitAPIKeyDraft() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let feedback = apiKeyFeedback {
                    Text(feedback)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                Image(systemName: "waveform").foregroundStyle(brandBlue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("语音输入 · \(voiceModel.asrEngineLabel)").font(.callout.weight(.medium)).lineLimit(1)
                    Text(voiceModel.ready ? "已预热 · \(voiceModel.jevEngineLabel)" : (voiceModel.failure ?? (voiceModel.isStarted ? voiceModel.loading : "启动时后台预热模型")))
                        .font(.caption)
                        .foregroundStyle(voiceModel.failure != nil ? .orange : .secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("日志") { session.revealAITraceInFinder() }
                    .font(.caption)
                    .help("在访达中打开总体 AI 日志（ohmydive.jsonl）")
                Button("热词 (\(hotwords.hotwords.count))") { showHotwordsPopover.toggle() }
                    .font(.caption)
                    .popover(isPresented: $showHotwordsPopover) {
                        HotwordEditorView(store: hotwords, asrEngineLabel: voiceModel.asrEngineLabel) { updated in
                            voiceModel.updateHotwords(updated)
                        }
                        .padding(16)
                        .frame(width: 350)
                    }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func commitAPIKeyDraft() {
        let value = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if let err = session.saveDeepSeekAPIKey(value) {
            apiKeyFeedback = err
        } else {
            apiKeyDraft = ""
            apiKeyFeedback = "已保存并重新预热语音引擎"
        }
    }

    private func voiceErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if !session.hasAPIKey {
                Button("去设置填写 Key") {
                    session.refreshAPIKeyStatus()
                    session.showSettings = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            } else {
                Button("重试") {
                    voiceModel.dismissBanner()
                    session.voice.quickCall()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button { voiceModel.dismissBanner() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭语音提示")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(.orange.opacity(0.28))
        )
    }

    private func permissionBadge(_ need: PermissionNeed, granted: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(need.title).font(.caption.weight(.medium))
            Button(granted ? "系统设置" : "去授权") { session.requestPermission(need) }
                .font(.caption)
                .buttonStyle(.link)
        }
        .help("\(need.title)：\(need.purpose)")
    }

    private var permissionOnboardingCard: some View {
        Group {
            if showRestartBanner {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(permissionCardTitle).font(.callout.weight(.semibold))
                        Text(permissionCardDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("立即重启") { session.restartApp() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(12)
                .background(.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(.green.opacity(0.28))
                )
            } else {
                HStack(alignment: .center, spacing: 12) {
                    DraggableAppBadge(
                        appURL: session.draggableAppURL,
                        style: .card,
                        onDragStarted: { session.handlePermissionDragStarted() },
                        onDragFinished: { session.handlePermissionDragEnded(succeeded: $0) },
                        onTap: { session.handlePermissionTileTap() }
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(permissionCardTitle).font(.callout.weight(.semibold))
                            Text("\(session.grantedPermissionCount)/\(session.requiredPermissions.count)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.orange.opacity(0.15), in: Capsule())
                                .foregroundStyle(.orange)
                            Spacer(minLength: 4)
                            Button { session.dismissPermissionReminder() } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                            .help("稍后再说")
                        }

                        Text("① 点下方打开系统设置  ② 按住左侧 OhMyDive 图标直接拖进列表")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        HStack(spacing: 7) {
                            ForEach(session.requiredPermissions) { need in
                                let granted = session.isGranted(need)
                                if granted {
                                    Label(need.title, systemImage: "checkmark.circle.fill")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 8)
                                        .frame(height: 24)
                                        .background(.green.opacity(0.12), in: Capsule())
                                } else {
                                    Button {
                                        session.openPermissionSettings(need)
                                    } label: {
                                        Label("打开\(need.title)", systemImage: "arrow.up.forward.app")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(need == .screenRecording ? brandBlue : .orange)
                                    .controlSize(.small)
                                }
                            }
                            if session.shouldOfferPostDragRestart {
                                Button("重启生效") { session.restartApp() }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.green)
                                    .controlSize(.small)
                            }
                            Spacer(minLength: 0)
                            Button("刷新") { session.refreshPermissions() }
                                .font(.caption2)
                                .buttonStyle(.link)
                        }

                        if let hint = session.permissionDragHint {
                            Text(hint)
                                .font(.caption2)
                                .foregroundStyle(brandBlue)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(11)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(.orange.opacity(0.25))
                )
            }
        }
    }

    private var permissionCardTitle: String {
        if showRestartBanner { return "屏幕录制已授权，重启后生效" }
        return session.mode == .act ? "拖拽授权即可开启「帮我执行」" : "拖拽授权即可开启「屏幕指引」"
    }

    private var permissionCardDetail: String {
        if showRestartBanner {
            return "macOS 要求新授予的屏幕录制权限在重启 OhMyDive 后生效。"
        }
        return session.missingPermissions.map { "\($0.title)：\($0.purpose)" }.joined(separator: " · ")
    }

    private var stopButton: some View {
        Button { session.stop() } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 27, height: 27)
                .background(.red, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("停止")
        .help("立即停止（也可动鼠标或连按两次 Esc）")
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            if !session.isWorking && !session.showSettings {
                if session.target == .phone {
                    HStack(spacing: 5) {
                        Image(systemName: "cable.connector")
                        Text("USB 直连 · 不占用 Mac 键鼠")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                } else {
                    Menu {
                        ForEach(DecisionMode.allCases, id: \.self) { option in
                            Button {
                                session.decisionMode = option
                            } label: {
                                if session.decisionMode == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(option.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cpu")
                            Text("策略 · \(session.decisionMode.rawValue)")
                        }
                        .font(.caption.weight(.medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("切换快决策自动重试 / 极速直出")
                }
            }

            if !session.isWorking && !session.missingPermissions.isEmpty {
                Button("授权 \(session.grantedPermissionCount)/\(session.requiredPermissions.count)") {
                    session.permissionReminderDismissed = false
                    session.showSettings = true
                }
                .font(.caption)
                .buttonStyle(.link)
                .help("查看并完成剩余权限授权")
            }

            Spacer()

            Text(footerHint).font(.caption).foregroundStyle(.secondary)
                .help("送检 \(st.captureStats.significantFrames) 帧 · 跳过 \(st.captureStats.skippedFrames) 帧")
        }
        .frame(height: 20)
    }

    private var footerHint: String {
        if session.target == .phone {
            if session.isWorking {
                return session.mode == .act ? "在 iPhone 窗口操作可随时接管 · 连按两次 Esc 停止" : "按蓝圈在手机上操作 · 连按两次 Esc 停止指引"
            }
            return "关闭 iPhone 窗口即回到 Mac · ⌥⇧Space 收起面板"
        }
        if session.isWorking {
            return session.mode == .act ? "动鼠标 1 秒后自动继续 · 连按 Esc 立即接管" : "连按两次 Esc 停止指引"
        }
        if session.shortcutRegistered {
            return "⌥⇧Space 展开或收起"
        }
        return "OhMyDive"
    }

    private var phaseLabel: String {
        switch st.phase {
        case .idle: return "就绪"
        case .observing: return "观察中"
        case .thinkingFast: return "快决策"
        case .thinkingSlow: return "慢思考"
        case .acting: return "执行中"
        case .guiding: return "屏幕指引"
        case .confirming: return "等待确认"
        case .completed: return "已完成"
        case .suspended: return "等待介入"
        case .failed: return "未完成"
        case .interrupted: return "已接管"
        }
    }

    private var phaseColor: Color {
        switch st.phase {
        case .completed: return .green
        case .confirming, .interrupted, .suspended, .failed: return .orange
        case .thinkingSlow: return .purple
        default: return brandBlue
        }
    }

    private func pathBadgeColor(_ path: DecisionPath) -> Color {
        switch path {
        case .local: return .teal
        case .fast, .streamedFast: return brandBlue
        case .fastRetry: return .orange
        case .asyncReflect: return .purple
        }
    }
}

/// Sleek Dynamic-Island completion/interruption capsule shown at top-center
/// after a task finishes in compact mode without covering the workspace.
struct CompactResultCapsuleView: View {
    let phase: TaskSessionState.Phase
    let message: String
    let subtitle: String
    var dragController: PanelDragController? = nil
    let onExpand: () -> Void
    let onDismiss: () -> Void
    @State private var isHoveringDragArea = false

    private var isCompleted: Bool { phase == .completed }

    private var accentColor: Color {
        isCompleted
            ? Color(red: 0.16, green: 0.84, blue: 0.54)
            : Color(red: 0.98, green: 0.62, blue: 0.18)
    }

    private var iconName: String {
        switch phase {
        case .completed: return "checkmark"
        case .suspended: return "pause.circle.fill"
        case .interrupted: return "hand.raised.fill"
        default: return "exclamationmark"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            let mainContent = HStack(spacing: 9) {
                CompactDragGrip(highlighted: isHoveringDragArea)
                ZStack {
                    Circle()
                        .fill(accentColor.opacity(0.20))
                        .frame(width: 28, height: 28)
                    Circle()
                        .fill(accentColor)
                        .frame(width: 21, height: 21)
                    Image(systemName: iconName)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(message.isEmpty ? (isCompleted ? "任务已完成" : "任务已结束") : message)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())

            if let dragController {
                mainContent
                    .overlay {
                        PanelDragSurface(
                            dragController: dragController,
                            showsGrabCursor: true,
                            accessibilityButtonLabel: "查看任务结果详情",
                            onClick: onExpand,
                            onDismiss: onDismiss,
                            onHoverChanged: { isHoveringDragArea = $0 }
                        )
                    }
                    .help("点按展开详情，按住拖动可自由移动位置")
            } else {
                Button(action: onExpand) {
                    mainContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看任务结果详情")
            }

            Button(action: onExpand) {
                Text("详情")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("展开查看完整执行轨迹")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.09), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
            .help("收起结果提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(width: 456, height: 52)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.09, blue: 0.14).opacity(0.96),
                    Color(red: 0.04, green: 0.05, blue: 0.08).opacity(0.95)
                ],
                startPoint: .top, endPoint: .bottom
            ),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(
                    colors: [accentColor.opacity(0.65), .white.opacity(0.14)],
                    startPoint: .leading, endPoint: .trailing
                ),
                lineWidth: 1.0
            )
        )
        .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
    }
}

/// Soft frosted panel background with subtle brand-tinted glows.
private struct PanelBackground: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.24, green: 0.80, blue: 1.0).opacity(0.07),
                            Color.clear,
                            Color(red: 0.36, green: 0.24, blue: 0.92).opacity(0.06)
                        ],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
        }
    }
}
