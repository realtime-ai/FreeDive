import AppKit
import DiveCore
import SwiftUI

/// The iPhone window. Open as long as the phone is what OhMyDive works on.
@MainActor
final class PhoneWindowController: NSObject, NSWindowDelegate {
    private let phone: PhoneSession
    private let onClose: () -> Void
    private let onFocusPanel: () -> Void
    private let onUseGuide: () -> Void
    private var window: NSWindow?
    private var hasPositionedOnce = false

    init(
        phone: PhoneSession,
        onClose: @escaping () -> Void,
        onFocusPanel: @escaping () -> Void = {},
        onUseGuide: @escaping () -> Void = {}
    ) {
        self.phone = phone
        self.onClose = onClose
        self.onFocusPanel = onFocusPanel
        self.onUseGuide = onUseGuide
    }

    func show(beside panelFrame: NSRect? = nil) {
        phone.open()
        let window = window ?? makeWindow(beside: panelFrame)
        self.window = window
        if !hasPositionedOnce, let panelFrame {
            position(window, beside: panelFrame)
            hasPositionedOnce = true
        }
        // Keep the side iPhone viewport visible without ripping text-entry focus if the user is still typing.
        window.orderFront(nil)
    }

    func bringToFront(beside panelFrame: NSRect? = nil) {
        guard let window else {
            show(beside: panelFrame)
            self.window?.makeKeyAndOrderFront(nil)
            return
        }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hide() {
        phone.close()
        window?.orderOut(nil)
    }

    private func makeWindow(beside panelFrame: NSRect?) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 832),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "OhMyDive · iPhone"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 312, height: 520)
        window.contentView = NSHostingView(
            rootView: PhoneWindowView(
                phone: phone,
                onSwitchToMac: onClose,
                onFocusPanel: onFocusPanel,
                onUseGuide: onUseGuide
            )
        )
        window.delegate = self
        if !window.setFrameUsingName("OhMyDivePhone") {
            position(window, beside: panelFrame)
        }
        hasPositionedOnce = true
        window.setFrameAutosaveName("OhMyDivePhone")
        return window
    }

    private func position(_ window: NSWindow, beside panelFrame: NSRect?) {
        let screen = panelFrame.flatMap { frame in
            NSScreen.screens.first { $0.frame.intersects(frame) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let width = window.frame.width
        let height = min(window.frame.height, visible.height - 24)
        let y = visible.maxY - height - 12
        let x: CGFloat
        if let panelFrame {
            let rightCandidate = panelFrame.maxX + 16
            if rightCandidate + width <= visible.maxX - 12 {
                x = rightCandidate
            } else {
                let leftCandidate = panelFrame.minX - width - 16
                x = leftCandidate >= visible.minX + 12 ? leftCandidate : (visible.maxX - width - 16)
            }
        } else {
            x = visible.maxX - width - 24
        }
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose()
        return false
    }
}

struct PhoneWindowView: View {
    @ObservedObject var phone: PhoneSession
    var onSwitchToMac: () -> Void = {}
    var onFocusPanel: () -> Void = {}
    var onUseGuide: () -> Void = {}

    private let brandBlue = Color(red: 0.12, green: 0.40, blue: 0.94)
    private let brandCyan = Color(red: 0.24, green: 0.80, blue: 1.0)

    var body: some View {
        VStack(spacing: 10) {
            topBar
            screen
            bottomBar
        }
        .padding(.horizontal, 14)
        .padding(.top, 34)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PhoneWindowBackdrop(brandCyan: brandCyan))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            phone.appBecameActive()
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(headerTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(capabilityBadge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(statusColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Color.primary.opacity(0.055), in: Capsule())

            Spacer(minLength: 4)

            Button(action: onFocusPanel) {
                Image(systemName: "command")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("聚焦 OhMyDive 主面板")
            .help("回到 OhMyDive 任务面板")

            Button(action: onSwitchToMac) {
                Label("回 Mac", systemImage: "macwindow")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(phone.agentIsActive)
            .opacity(phone.agentIsActive ? 0.45 : 1)
            .help("关闭 iPhone 窗口并切回控制 Mac")
        }
    }

    private var headerTitle: String {
        let name = phone.status.device?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "iPhone" : name
    }

    private var capabilityBadge: String {
        if phone.agentIsActive { return phone.agentIsWaiting ? "人工接管" : "AI 控制中" }
        if phone.target != nil { return "屏幕指引" }
        if phone.status.canTouch { return "可操作" }
        if phone.status.hasPicture { return "仅可查看" }
        if phone.status.capture == .reconnecting { return "重连中" }
        return "待连接"
    }

    private var statusColor: Color {
        if phone.agentIsActive { return phone.agentIsWaiting ? .orange : brandBlue }
        if phone.target != nil { return brandBlue }
        if phone.status.canTouch { return .green }
        return phone.status.hasPicture ? .orange : .secondary
    }

    private var activeBorderColor: Color {
        if phone.agentIsActive { return phone.agentIsWaiting ? .orange : brandBlue }
        if phone.target != nil { return brandBlue.opacity(0.85) }
        return Color.primary.opacity(0.16)
    }

    private var activeBorderWidth: CGFloat {
        (phone.agentIsActive || phone.target != nil) ? 3 : 1
    }

    // MARK: Picture

    @ViewBuilder
    private var screen: some View {
        if let size = phone.frameSize {
            GeometryReader { space in
                let scale = min(space.size.width / size.width, space.size.height / size.height)
                let shown = CGSize(width: size.width * scale, height: size.height * scale)
                let radius = min(shown.width, shown.height) * 0.11
                PhoneScreenView(phone: phone, cornerRadius: radius)
                    .frame(width: shown.width, height: shown.height)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(activeBorderColor, lineWidth: activeBorderWidth)
                            .allowsHitTesting(false)
                    }
                    .shadow(
                        color: phone.agentIsActive ? activeBorderColor.opacity(0.28) : Color.black.opacity(0.16),
                        radius: phone.agentIsActive ? 14 : 10,
                        y: 4
                    )
                    .opacity(phone.status.hasPicture ? 1 : 0.45)
                    .overlay(alignment: .top) { activeBanner.padding(.top, 10) }
                    .overlay(alignment: .bottom) { notes.padding(12) }
                    .position(x: space.size.width / 2, y: space.size.height / 2)
            }
        } else {
            VStack {
                Spacer()
                if let card = phone.status.card {
                    PhoneSetupCardView(card: card, phone: phone, onUseGuide: onUseGuide)
                } else {
                    ProgressView()
                        .controlSize(.regular)
                    Text(phone.status.line)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.top, 10)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var activeBanner: some View {
        if phone.agentIsActive {
            HStack(spacing: 6) {
                Circle()
                    .fill(phone.agentIsWaiting ? Color.orange : brandCyan)
                    .frame(width: 6.5, height: 6.5)
                Text(phone.agentIsWaiting ? "你正在操作，AI 已暂停" : "AI 正在操作 · 点击即接管 · 双击 Esc 停止")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.74), in: Capsule())
            .overlay(Capsule().strokeBorder((phone.agentIsWaiting ? Color.orange : brandCyan).opacity(0.55), lineWidth: 0.9))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .allowsHitTesting(false)
        }
    }

    /// On top of the picture, which stays visible.
    @ViewBuilder
    private var notes: some View {
        VStack(spacing: 8) {
            if let hint = phone.hint {
                Text(hint)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.74), in: Capsule())
                    .allowsHitTesting(false)
            }
            // Hide touch-setup cards while Screen Guidance is actively highlighting a target.
            if let card = phone.status.card, phone.target == nil {
                PhoneSetupCardView(card: card, phone: phone, onUseGuide: onUseGuide)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.white.opacity(0.24), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            }
        }
    }

    // MARK: Buttons

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                button("主屏幕", icon: "house", .home, help: "回到主屏幕（⇧⌘H）")
                button("App 切换", icon: "square.stack", .appSwitcher, help: "打开 App 切换（⇧⌘A）")
                button("锁屏", icon: "lock", .lock, help: "锁定或点亮屏幕（⇧⌘L）")
            }
            .disabled(!phone.status.canTouch)

            if phone.status.canTouch && !phone.agentIsActive {
                Text("直接用鼠标点按/滑动或打字 · ⌘V 粘贴 · ⇧⌘H 主屏幕")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func button(_ title: String, icon: String, _ button: PhoneButton, help: String) -> some View {
        Button { phone.press(button) } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(phone.status.canTouch ? 1 : 0.42)
        .help(help)
    }
}

private struct PhoneWindowBackdrop: View {
    let brandCyan: Color

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            LinearGradient(
                colors: [
                    brandCyan.opacity(0.06),
                    Color.clear,
                    Color(red: 0.36, green: 0.24, blue: 0.92).opacity(0.05)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }
}

/// What the person has to do next, and why. One at a time, and it goes away by itself.
struct PhoneSetupCardView: View {
    let card: PhoneSetupCard
    let phone: PhoneSession
    var onUseGuide: () -> Void = {}

    private let brandBlue = Color(red: 0.12, green: 0.40, blue: 0.94)

    var body: some View {
        VStack(spacing: 10) {
            stageIndicator
            Image(systemName: icon)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(brandBlue)
                .frame(width: 44, height: 44)
                .background(brandBlue.opacity(0.11), in: Circle())
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if card == .installingImage {
                ProgressView().controlSize(.small)
            }
            HStack(spacing: 8) {
                if let action {
                    Button(action.0, action: action.1)
                        .buttonStyle(.borderedProminent)
                        .tint(brandBlue)
                        .controlSize(.regular)
                }
                if card.supportsGuideFallback && phone.status.hasPicture && card != .installingImage {
                    Button("先用屏幕指引", action: onUseGuide)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 312)
    }

    private var stageIndicator: some View {
        HStack(spacing: 6) {
            ForEach(PhoneSetupStage.allCases, id: \.rawValue) { stage in
                let completed = stage.rawValue < card.stage.rawValue
                let current = stage == card.stage
                HStack(spacing: 3) {
                    Image(systemName: completed ? "checkmark.circle.fill" : "\(stage.rawValue).circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(stage.title)
                        .font(.system(size: 10.5, weight: current ? .semibold : .medium))
                }
                .foregroundStyle(completed ? Color.green : (current ? brandBlue : Color.secondary.opacity(0.65)))
                if stage != .touch {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary.opacity(0.4))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }

    private var icon: String {
        switch card {
        case .plugIn: return "cable.connector"
        case .unlock: return "lock.open"
        case .trust, .trustDenied: return "hand.raised"
        case .allowCamera, .cameraRestricted: return "camera"
        case .developerMode: return "hammer"
        case .installImage, .installingImage, .needsXcode: return "square.and.arrow.down"
        default: return "exclamationmark.triangle"
        }
    }

    private var title: String {
        switch card {
        case .helperMissing: return "缺少 iPhone 连接组件"
        case .helperBroken: return "iPhone 连接组件已退出"
        case .plugIn: return "用数据线连接 iPhone"
        case .unlock: return "请解锁 iPhone"
        case .trust: return "请在 iPhone 上点「信任」"
        case .trustDenied: return "iPhone 没有信任这台 Mac"
        case .allowCamera: return "请允许使用相机"
        case .cameraRestricted: return "这台 Mac 限制了相机权限"
        case .noPicture: return "没有收到 iPhone 画面"
        case .developerMode: return "要操作 iPhone，请打开开发者模式"
        case .installImage(let replace): return replace ? "需要更新开发者支持文件" : "还差一步：安装开发者支持文件"
        case .needsXcode: return "需要 Xcode 27 或更新版本"
        case .installingImage: return "正在安装…"
        case .imageFailed: return "安装没有完成"
        case .busy: return "另一个 App 正在控制这台 iPhone"
        case .touchFailed: return "暂时无法操作 iPhone"
        }
    }

    private var detail: String {
        switch card {
        case .helperMissing: return "这个版本没有带上它。请用 scripts/package.sh 重新打包，或先在 apps/macos/PhoneHelper 里运行 cargo build --release。"
        case .helperBroken: return "点「重试」重新启动它。"
        case .plugIn: return "请用能传数据的线。只能充电的线不行。"
        case .unlock: return "解锁后会自动继续。"
        case .trust: return "解锁 iPhone，在弹窗里点「信任」，再输入锁屏密码。之后会自动继续。"
        case .trustDenied: return "点「重试」，iPhone 会再问一次。"
        case .allowCamera: return "macOS 把 USB iPhone 的画面归入相机权限。OhMyDive 不会使用 Mac 的摄像头。"
        case .cameraRestricted: return "请联系管理这台 Mac 的人。"
        case .noPicture: return "请确认 iPhone 已解锁，重新插拔数据线，再点「重试」。"
        case .developerMode:
            return "现在只能看画面。\n1. 在 iPhone 上打开「设置 → 隐私与安全性 → 开发者模式」，按提示重启。\n2. 重启后解锁，在弹窗里再确认一次。\n看不到这一项时，请退出「设置」再打开。"
        case .installImage: return "会从这台 Mac 的 Xcode 安装到 iPhone，需要联网向 Apple 验证。请保持 iPhone 解锁，不要拔线。"
        case .needsXcode: return "现在只能看画面。操作 iPhone 要用到 Xcode 自带的文件。请安装 Xcode，打开一次并勾选 iOS，再点「重试」。"
        case .installingImage: return "请保持 iPhone 解锁，不要拔线。"
        case .imageFailed(let error):
            switch error {
            case .signing: return "没有拿到 Apple 的验证结果，请检查网络。"
            case .locked: return "iPhone 已锁定，请解锁后重试。"
            case .deviceGone: return "iPhone 断开了，请检查数据线。"
            case .other: return "请重启 iPhone 后重试。"
            }
        case .busy: return "请先退出那个 App，再点「重试」。"
        case .touchFailed: return "画面还能看。请重新插拔数据线，或重启 iPhone 后重试。"
        }
    }

    private var action: (String, () -> Void)? {
        switch card {
        case .plugIn, .unlock, .trust, .cameraRestricted, .installingImage: return nil
        case .allowCamera: return ("打开隐私设置", phone.openCameraSettings)
        case .developerMode: return ("我已打开，重新检测", phone.tryAgain)
        case .installImage(let replace): return ("安装到 iPhone", { phone.installImage(replace: replace) })
        case .imageFailed: return ("重试", { phone.installImage(replace: phone.replacesImage) })
        default: return ("重试", phone.tryAgain)
        }
    }
}
