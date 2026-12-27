import Foundation

/// The messages between the app and `ohmydive-phone`, one JSON object per line.
/// `PhoneHelper/README.md` documents them and `PhoneHelper/src/protocol.rs` is the other side.

public struct PhoneTouch: Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case down, move, up, cancel }

    public var phase: Phase
    /// 0...1 of the visible picture, origin at the top left.
    public var x: Double
    public var y: Double

    public init(phase: Phase, x: Double, y: Double) {
        self.phase = phase
        self.x = x
        self.y = y
    }
}

public enum PhoneButton: String, Codable, Sendable {
    case home, appSwitcher = "app_switcher", lock
}

/// One thing the agent's finger or keyboard does. Points are 0...1 of the picture.
public enum PhoneInput: Equatable, Sendable {
    case tap(x: Double, y: Double)
    case doubleTap(x: Double, y: Double)
    case longPress(x: Double, y: Double)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, ms: Int)
    /// A USB HID usage of the keyboard page.
    case key(usage: Int, times: Int)
    case button(PhoneButton)
    case text(String)
    /// Launches an installed app directly by display name or bundle ID over CoreDevice.
    case openApp(name: String)

    var json: [String: Any] {
        switch self {
        case .tap(let x, let y): return ["kind": "tap", "x": x, "y": y]
        case .doubleTap(let x, let y): return ["kind": "double_tap", "x": x, "y": y]
        case .longPress(let x, let y): return ["kind": "long_press", "x": x, "y": y]
        case .swipe(let fromX, let fromY, let toX, let toY, let ms):
            return ["kind": "swipe", "from": [fromX, fromY], "to": [toX, toY], "ms": ms]
        case .key(let usage, let times): return ["kind": "key", "usage": usage, "times": times]
        case .button(let button): return ["kind": "button", "button": button.rawValue]
        case .text(let text): return ["kind": "text", "text": text]
        case .openApp(let name): return ["kind": "open_app", "name": name]
        }
    }
}

public enum PhoneCommand: Equatable, Sendable {
    case connect(id: String, session: Int)
    case disconnect
    case pair(id: String)
    case revealDeveloperMode(id: String)
    case installImage(id: String, directory: String, replace: Bool)
    case frame(width: Int, height: Int)
    case touch(PhoneTouch)
    case key(usage: Int, down: Bool)
    case button(PhoneButton)
    case text(String)
    case grant
    case revoke
    case agent(seq: Int, grant: Int, input: PhoneInput)

    private var json: [String: Any] {
        switch self {
        case .connect(let id, let session): return ["type": "connect", "id": id, "session": session]
        case .disconnect: return ["type": "disconnect"]
        case .pair(let id): return ["type": "pair", "id": id]
        case .revealDeveloperMode(let id): return ["type": "reveal_developer_mode", "id": id]
        case .installImage(let id, let directory, let replace):
            return ["type": "install_image", "id": id, "dir": directory, "replace": replace]
        case .frame(let width, let height): return ["type": "frame", "width": width, "height": height]
        case .touch(let touch): return ["type": "touch", "phase": touch.phase.rawValue, "x": touch.x, "y": touch.y]
        case .key(let usage, let down): return ["type": "key", "usage": usage, "down": down]
        case .button(let button): return ["type": "button", "button": button.rawValue]
        case .text(let text): return ["type": "text", "text": text]
        case .grant: return ["type": "grant"]
        case .revoke: return ["type": "revoke"]
        case .agent(let seq, let grant, let input):
            return ["type": "agent", "seq": seq, "grant": grant, "action": input.json]
        }
    }

    /// One line, with its end.
    public func encoded() -> Data {
        var line = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        line.append(0x0A)
        return line
    }
}

public enum PhoneTrust: String, Codable, Sendable {
    case trusted, untrusted, pending, denied, locked, unknown

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

public struct PhoneDevice: Codable, Equatable, Identifiable, Sendable {
    /// The UDID. Never log this.
    public let id: String
    public let name: String
    public let model: String
    public let osVersion: String
    public let trust: PhoneTrust

    enum CodingKeys: String, CodingKey {
        case id, name, model, trust, osVersion = "os_version"
    }

    public init(id: String, name: String, model: String, osVersion: String, trust: PhoneTrust) {
        self.id = id
        self.name = name
        self.model = model
        self.osVersion = osVersion
        self.trust = trust
    }
}

/// Why touch does not work. The picture does not depend on any of these.
public enum PhoneControlProblem: String, Codable, Sendable {
    case developerModeOff = "developer_mode_off"
    case imageMissing = "ddi_missing"
    case imageOutdated = "ddi_outdated"
    case untrusted, locked, busy
    case deviceGone = "device_gone"
    case error

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .error
    }
}

public enum PhoneControlState: Equatable, Sendable {
    case closed
    case connecting
    case ready
    case unavailable(PhoneControlProblem)
}

public enum PhoneSetupStep: String, Codable, Sendable {
    case pair, revealDeveloperMode = "reveal_developer_mode", installImage = "install_image"
}

public enum PhoneSetupError: String, Codable, Sendable {
    case signing, locked, deviceGone = "device_gone", other

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

public enum PhoneAgentError: String, Codable, Error, Sendable {
    /// The person took over.
    case revoked
    /// Nothing was sent to the phone.
    case refused
    /// The connection is gone or broke.
    case failed
}

public enum PhoneEvent: Equatable, Sendable {
    case hello(version: String)
    case devices([PhoneDevice])
    case control(session: Int, state: PhoneControlState, detail: String?)
    case granted(Int)
    case revoked(Int)
    case agentResult(seq: Int, error: PhoneAgentError?, detail: String?)
    case setup(PhoneSetupStep, ok: Bool, error: PhoneSetupError?)
    case badCommand(String)
    case unknown(String)

    private struct Line: Decodable {
        let type: String
        let version: String?
        let devices: [PhoneDevice]?
        let session: Int?
        let state: String?
        let reason: PhoneControlProblem?
        let detail: String?
        let grant: Int?
        let seq: Int?
        let ok: Bool?
        let step: PhoneSetupStep?
        /// Each kind of event has its own set.
        let error: String?
    }

    /// Nil for a line that lacks what its type needs.
    public init?(line: Data) {
        guard let line = try? JSONDecoder().decode(Line.self, from: line) else { return nil }
        switch line.type {
        case "hello":
            self = .hello(version: line.version ?? "")
        case "devices":
            guard let devices = line.devices else { return nil }
            self = .devices(devices)
        case "control":
            guard let session = line.session, let name = line.state else { return nil }
            let state: PhoneControlState
            switch name {
            case "connecting": state = .connecting
            case "ready": state = .ready
            case "closed": state = .closed
            default: state = .unavailable(line.reason ?? .error)
            }
            self = .control(session: session, state: state, detail: line.detail)
        case "granted":
            guard let grant = line.grant else { return nil }
            self = .granted(grant)
        case "revoked":
            guard let grant = line.grant else { return nil }
            self = .revoked(grant)
        case "agent_result":
            guard let seq = line.seq, let ok = line.ok else { return nil }
            let error = ok ? nil : line.error.flatMap(PhoneAgentError.init) ?? .failed
            self = .agentResult(seq: seq, error: error, detail: line.detail)
        case "setup":
            guard let step = line.step, let ok = line.ok else { return nil }
            self = .setup(step, ok: ok, error: ok ? nil : line.error.flatMap(PhoneSetupError.init) ?? .other)
        case "bad_command":
            self = .badCommand(line.detail ?? "")
        default:
            self = .unknown(line.type)
        }
    }
}

/// Cuts a byte stream into lines.
public struct PhoneLineSplitter: Sendable {
    private var rest = Data()

    public init() {}

    public mutating func append(_ chunk: Data) -> [Data] {
        rest.append(chunk)
        var lines: [Data] = []
        while let end = rest.firstIndex(of: 0x0A) {
            let line = Data(rest[rest.startIndex..<end])
            if !line.isEmpty { lines.append(line) }
            rest = Data(rest[rest.index(after: end)...])
        }
        return lines
    }
}
