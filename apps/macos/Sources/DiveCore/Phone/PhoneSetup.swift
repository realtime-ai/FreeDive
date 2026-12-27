import Foundation

/// Which step of the 3-step iPhone setup flow a setup card belongs to.
public enum PhoneSetupStage: Int, CaseIterable, Equatable, Sendable {
    case connection = 1
    case picture = 2
    case touch = 3

    public var title: String {
        switch self {
        case .connection: return "连接"
        case .picture: return "画面"
        case .touch: return "触控"
        }
    }
}

/// What the iPhone window asks of the person right now. At most one thing at a time.
public enum PhoneSetupCard: Equatable, Sendable {
    case helperMissing
    case helperBroken
    case plugIn
    case unlock
    case trust
    case trustDenied
    case allowCamera
    case cameraRestricted
    /// The picture did not come.
    case noPicture
    case developerMode
    case installImage(replace: Bool)
    /// There is no usable image on this Mac.
    case needsXcode
    case installingImage
    case imageFailed(PhoneSetupError)
    case busy
    case touchFailed

    public var stage: PhoneSetupStage {
        switch self {
        case .helperMissing, .helperBroken, .plugIn, .unlock, .trust, .trustDenied:
            return .connection
        case .allowCamera, .cameraRestricted, .noPicture:
            return .picture
        case .developerMode, .installImage, .needsXcode, .installingImage, .imageFailed, .busy, .touchFailed:
            return .touch
        }
    }

    /// Cards shown while the live picture is already usable (so screen guidance works right away).
    public var supportsGuideFallback: Bool {
        stage == .touch
    }
}

/// Everything the state of the window follows from.
public struct PhoneStatus: Equatable, Sendable {
    public enum Helper: Equatable, Sendable { case missing, broken, starting, running }
    public enum ImageSetup: Equatable, Sendable { case none, running, failed(PhoneSetupError) }

    public var helper: Helper = .starting
    public var device: PhoneDevice?
    public var capture: PhoneCaptureState = .idle
    public var control: PhoneControlState = .closed
    public var imageSetup: ImageSetup = .none
    /// A usable developer image is on this Mac.
    public var hasLocalImage = false

    public init() {}

    public var hasPicture: Bool {
        if case .live = capture { return true }
        return false
    }

    public var canTouch: Bool { hasPicture && control == .ready }

    /// Only a phone that trusts this Mac shows its screen. `unknown` may still turn out fine.
    public var mayCapture: Bool {
        guard helper == .running, let device else { return false }
        return device.trust == .trusted || device.trust == .unknown
    }

    public var card: PhoneSetupCard? {
        switch helper {
        case .missing: return .helperMissing
        case .broken: return .helperBroken
        case .starting: return nil
        case .running: break
        }
        if hasPicture { return touchCard }
        if capture == .failed(.cameraDenied) { return .allowCamera }
        if capture == .failed(.cameraRestricted) { return .cameraRestricted }
        if capture == .reconnecting { return nil }
        guard let device else { return .plugIn }
        switch device.trust {
        case .untrusted, .pending: return .trust
        case .denied: return .trustDenied
        case .locked: return .unlock
        case .trusted, .unknown: break
        }
        if case .failed = capture { return .noPicture }
        return nil
    }

    private var touchCard: PhoneSetupCard? {
        switch imageSetup {
        case .running: return .installingImage
        case .failed(let error): return .imageFailed(error)
        case .none: break
        }
        guard case .unavailable(let problem) = control else { return nil }
        switch problem {
        case .developerModeOff: return .developerMode
        case .imageMissing: return hasLocalImage ? .installImage(replace: false) : .needsXcode
        case .imageOutdated: return hasLocalImage ? .installImage(replace: true) : .needsXcode
        case .untrusted: return .trust
        case .locked: return .unlock
        case .busy: return .busy
        case .deviceGone, .error: return .touchFailed
        }
    }

    /// The line at the top of the window.
    public var line: String {
        let name = device?.name ?? "iPhone"
        switch capture {
        case .live:
            switch control {
            case .ready: return "\(name) · 可以操作"
            case .connecting: return "\(name) · 正在打开触控…"
            case .closed: return "\(name) · 正在连接触控…"
            case .unavailable: return "\(name) · 仅可查看"
            }
        case .reconnecting: return "\(name) · 连接断开，正在重连…"
        case .waitingForDevice, .starting: return "\(name) · 正在获取画面…"
        case .failed, .idle: return device == nil ? "等待连接 iPhone" : "\(name) · 未连接"
        }
    }

    /// Short status badge shared by the main OhMyDive command panel header pill.
    public var shortBadge: String {
        if canTouch { return "可操作" }
        if hasPicture {
            if imageSetup == .running { return "安装中" }
            return control == .connecting || control == .closed ? "连触控中" : "仅可查看"
        }
        if capture == .reconnecting { return "重连中" }
        if device != nil { return "待授权" }
        return "待连接"
    }

    /// Concise title + subtitle for the inline status strip in the OhMyDive command panel.
    public var panelSummary: (title: String, detail: String) {
        let name = device?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = name.isEmpty ? "iPhone" : name
        if canTouch {
            return ("\(label) 已就绪", "画面和触控均已打通，可直接发起「帮我执行」或「屏幕指引」")
        }
        if let card {
            switch card {
            case .helperMissing:
                return ("缺少 iPhone 连接组件", "请先编译或打包带 ohmydive-phone 的版本")
            case .helperBroken:
                return ("iPhone 连接组件已退出", "点击右侧按钮重新启动")
            case .plugIn:
                return ("等待连接 iPhone", "用数据线接上 iPhone 并解锁，右侧窗口会逐步引导")
            case .unlock:
                return ("请解锁 \(label)", "解锁后会自动读取画面并连接触控")
            case .trust:
                return ("请在 \(label) 上点「信任」", "确认信任并输入锁屏密码后自动继续")
            case .trustDenied:
                return ("\(label) 尚未信任这台 Mac", "点击重试，在手机弹窗里点「信任」")
            case .allowCamera:
                return ("请允许相机权限以显示画面", "macOS 将 USB iPhone 画面归入相机权限")
            case .cameraRestricted:
                return ("相机权限受系统限制", "请联系管理员开启相机权限")
            case .noPicture:
                return ("暂未收到 \(label) 画面", "确认手机已解锁并重新插拔数据线后重试")
            case .developerMode:
                return ("\(label) 仅可查看 · 需打开开发者模式", "现在可以先用「屏幕指引」，打开开发者模式后解锁代操作")
            case .installImage(let replace):
                return (replace ? "需更新 \(label) 开发者支持文件" : "还差一步：安装开发者支持文件", "画面已就绪，安装后即可由 AI 操作手机")
            case .needsXcode:
                return ("\(label) 仅可查看 · 需 Xcode 27+", "画面已就绪，可先用「屏幕指引」")
            case .installingImage:
                return ("正在安装开发者支持文件…", "请保持 \(label) 解锁，不要拔掉数据线")
            case .imageFailed:
                return ("开发者支持文件安装未完成", "画面仍可查看，可先重试安装或改用「屏幕指引」")
            case .busy:
                return ("另一个 App 正在控制 \(label)", "退出该 App 后重试，当前可先用「屏幕指引」")
            case .touchFailed:
                return ("\(label) 触控暂不可用", "画面仍可查看，可重试触控或改用「屏幕指引」")
            }
        }
        if capture == .reconnecting {
            return ("\(label) 连接断开，正在重连…", "请检查数据线并保持手机解锁")
        }
        if hasPicture {
            return ("\(label) 画面已就绪，正在连接触控…", "稍候几秒即可代操作，或现在先用「屏幕指引」")
        }
        return ("正在连接 \(label)…", "右侧 iPhone 窗口会自动推进连接状态")
    }
}

/// The developer image in Xcode's folder. The touch service of the phone is part of it, and only Apple may hand it out,
/// so the app never ships it.
public enum PhoneDeveloperImage {
    /// The first Xcode whose image has the touch service.
    static let oldestMajor = 27
    public static let xcodeFolder = URL(fileURLWithPath: "/Library/Developer/DeveloperDiskImages/iOS_DDI")

    /// The folder to install from.
    public static func local(in folder: URL = xcodeFolder) -> URL? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("version.plist")),
              let version = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let build = version["ProductBuildVersion"] as? String,
              let major = Int(build.prefix { $0.isNumber }), major >= oldestMajor else { return nil }
        let restore = folder.appendingPathComponent("Restore")
        let manifest = restore.appendingPathComponent("BuildManifest.plist").path
        return FileManager.default.fileExists(atPath: manifest) ? restore : nil
    }
}
