import AppKit
import DiveCore
import SwiftUI

/// The iPhone window. Open as long as the phone is what OhMyDive works on.
@MainActor
final class PhoneWindowController: NSObject, NSWindowDelegate {
    private let phone: PhoneSession
    private let onClose: () -> Void
    private var window: NSWindow?

    init(phone: PhoneSession, onClose: @escaping () -> Void) {
        self.phone = phone
        self.onClose = onClose
    }

    func show() {
        phone.open()
        let window = window ?? makeWindow()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    func hide() {
        phone.close()
        window?.orderOut(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "iPhone"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 300, height: 480)
        window.contentView = NSHostingView(rootView: PhoneWindowView(phone: phone))
        window.delegate = self
        // Beside the panel, which sits at the top in the middle.
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let height = min(window.frame.height, visible.height - 24)
            window.setFrame(NSRect(x: visible.maxX - window.frame.width - 24, y: visible.maxY - height - 12,
                                   width: window.frame.width, height: height), display: false)
        }
        window.setFrameAutosaveName("OhMyDivePhone")
        return window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose()
        return false
    }
}

struct PhoneWindowView: View {
    @ObservedObject var phone: PhoneSession

    var body: some View {
        VStack(spacing: 10) {
            statusLine
            screen
            bottomBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            phone.appBecameActive()
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 7, height: 7)
            Text(phone.agentIsWaiting ? "你正在操作，AI 已暂停" : (phone.agentIsActive ? "AI 正在使用 iPhone · 按两次 Esc 停止" : phone.status.line))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity)
    }

    private var statusColor: Color {
        if phone.agentIsActive { return phone.agentIsWaiting ? .orange : .blue }
        if phone.status.canTouch { return .green }
        return phone.status.hasPicture ? .orange : .secondary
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
                            .strokeBorder(phone.agentIsActive ? Color.blue : Color.primary.opacity(0.18),
                                          lineWidth: phone.agentIsActive ? 3 : 1)
                            .allowsHitTesting(false)
                    }
                    .opacity(phone.status.hasPicture ? 1 : 0.45)
                    .overlay(alignment: .bottom) { notes.padding(12) }
                    .position(x: space.size.width / 2, y: space.size.height / 2)
            }
        } else {
            VStack {
                Spacer()
                if let card = phone.status.card {
                    PhoneSetupCardView(card: card, phone: phone)
                } else {
                    ProgressView()
                    Text(phone.status.line).font(.callout).foregroundStyle(.secondary).padding(.top, 8)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }

    /// On top of the picture, which stays visible.
    @ViewBuilder
    private var notes: some View {
        VStack(spacing: 8) {
            if let hint = phone.hint {
                Text(hint)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .allowsHitTesting(false)
            }
            if let card = phone.status.card {
                PhoneSetupCardView(card: card, phone: phone)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    // MARK: Buttons

    private var bottomBar: some View {
        HStack(spacing: 8) {
            button("主屏幕", icon: "house", .home, help: "回到主屏幕（⇧⌘H）")
            button("App 切换", icon: "square.stack", .appSwitcher, help: "打开 App 切换（⇧⌘A）")
            button("锁屏", icon: "lock", .lock, help: "锁定或点亮屏幕（⇧⌘L）")
        }
        .disabled(!phone.status.canTouch)
    }

    private func button(_ title: String, icon: String, _ button: PhoneButton, help: String) -> some View {
        Button { phone.press(button) } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(phone.status.canTouch ? 1 : 0.4)
        .help(help)
    }
}

/// What the person has to do next, and why. One at a time, and it goes away by itself.
struct PhoneSetupCardView: View {
    let card: PhoneSetupCard
    let phone: PhoneSession

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 24)).foregroundStyle(.blue)
            Text(title).font(.system(size: 14, weight: .semibold)).multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if card == .installingImage { ProgressView().controlSize(.small) }
            if let action {
                Button(action.0, action: action.1).buttonStyle(.borderedProminent).controlSize(.regular)
            }
        }
        .padding(16)
        .frame(maxWidth: 300)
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
