import Foundation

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
