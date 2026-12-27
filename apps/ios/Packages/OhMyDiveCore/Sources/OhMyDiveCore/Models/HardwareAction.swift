import Foundation

/// 软硬件解耦的标准化原子动作协议。
/// 坐标一律使用归一化值 (0.0...1.0)，由硬件层结合当前屏幕旋转方向转换为 HID 0..32767。
public enum HardwareAction: Codable, Equatable, Sendable {
    case tap(xNorm: Double, yNorm: Double, label: String? = nil)
    case longPress(xNorm: Double, yNorm: Double, durationMs: Int = 550, label: String? = nil)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMs: Int = 320)
    case typeText(text: String, strategy: TextInputStrategy = .hidUnicode)
    case hotkey(keys: [String])
    case home
    case emergencyStop

    public var summary: String {
        switch self {
        case let .tap(x, y, label):
            if let label, !label.isEmpty {
                return "点击「\(label)」(\(Self.fmt(x)), \(Self.fmt(y)))"
            }
            return "点击坐标 (\(Self.fmt(x)), \(Self.fmt(y)))"
        case let .longPress(x, y, durationMs, label):
            if let label, !label.isEmpty {
                return "长按「\(label)」\(durationMs)ms"
            }
            return "长按 (\(Self.fmt(x)), \(Self.fmt(y))) \(durationMs)ms"
        case let .swipe(fx, fy, tx, ty, _):
            return "滑动 (\(Self.fmt(fx)),\(Self.fmt(fy))) → (\(Self.fmt(tx)),\(Self.fmt(ty)))"
        case let .typeText(text, _):
            let preview = text.count > 16 ? String(text.prefix(16)) + "…" : text
            return "输入文字「\(preview)」"
        case let .hotkey(keys):
            return "组合键 \(keys.joined(separator: "+"))"
        case .home:
            return "返回主屏幕"
        case .emergencyStop:
            return "硬件紧急停止"
        }
    }

    /// 转换为 ESP32-S3 HID Digitizer (Usage Page 0x0D) 的 0..32767 绝对整数坐标
    public static func toHIDCoordinate(_ norm: Double) -> UInt16 {
        let clamped = min(max(norm, 0.0), 1.0)
        return UInt16((clamped * 32767.0).rounded())
    }

    private static func fmt(_ v: Double) -> String {
        String(format: "%.2f", v)
    }
}

public struct ActionReceipt: Codable, Equatable, Sendable {
    public let id: UUID
    public let action: HardwareAction
    public let channel: String
    public let executedAt: Date
    public let latencyMs: Int
    public let accepted: Bool
    public let note: String?

    public init(
        id: UUID = UUID(),
        action: HardwareAction,
        channel: String,
        executedAt: Date = Date(),
        latencyMs: Int,
        accepted: Bool,
        note: String? = nil
    ) {
        self.id = id
        self.action = action
        self.channel = channel
        self.executedAt = executedAt
        self.latencyMs = latencyMs
        self.accepted = accepted
        self.note = note
    }
}

public enum HardwareActuatorError: Error, LocalizedError, Equatable, Sendable {
    case disconnected
    case hidNotReady
    case notCalibrated
    case emergencyStopped
    case outOfBoundsCoordinate
    case receiptTimeout(commandId: String)
    case transportFailure(String)

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            return "伴侣硬件未连接，请先配对 ESP32-S3 或开启演示模式。"
        case .hidNotReady:
            return "ESP32-S3 蓝牙已连上，但系统 HID 加密通道尚未就绪，请在 iPhone 蓝牙设置中完成配对。"
        case .notCalibrated:
            return "ESP32-S3 尚未完成当前屏幕方向的坐标校准，请先点击靶心完成校准。"
        case .emergencyStopped:
            return "硬件已处于急停状态，需手动恢复后再继续执行。"
        case .outOfBoundsCoordinate:
            return "动作坐标超出屏幕范围 (0.0 ~ 1.0)。"
        case let .receiptTimeout(commandId):
            return "等待 ESP32-S3 执行回执超时（\(commandId)），已暂停任务以防重复操作。"
        case let .transportFailure(reason):
            return "硬件通道通信失败：\(reason)"
        }
    }
}

/// 统一硬件执行器协议：后续接入真实 ESP32-S3（Cloud MQTT 或 BLE GATT）只需实现此协议，无需改动 UI 层。
public protocol HardwareActuator: Sendable {
    var channelName: String { get }
    var isConnected: Bool { get async }
    func execute(_ action: HardwareAction) async throws -> ActionReceipt
    func emergencyStop() async
}

/// 标准 BLE GATT UUID 约定（免 MFi，与后续 ESP32-S3 固件直接对齐）
public enum ESP32BLEContract {
    /// 通用 HID over GATT Service (iOS 系统原生接管)
    public static let standardHIDServiceUUID = "1812"
    /// OhMyDive 自定义指令通道 Service (供 App 离线直连控制 ESP32)
    public static let commandServiceUUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    /// Write Characteristic: 发送 JSON 编码的 HardwareAction
    public static let commandWriteCharUUID = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    /// Notify Characteristic: 接收 ESP32 返回的 ActionReceipt / 电量 / 急停事件
    public static let telemetryNotifyCharUUID = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
}

/// 内置虚拟硬件仿真器：用于硬件未到位前的全流程联调，以及 App Store 审核 Demo Mode。
public actor MockHardwareActuator: HardwareActuator {
    public nonisolated let channelName: String = "demo-mock"
    private var connected: Bool
    private var stopped: Bool = false
    private var simulatedLatencyMs: Int
    private var history: [ActionReceipt] = []

    public init(connected: Bool = true, simulatedLatencyMs: Int = 24) {
        self.connected = connected
        self.simulatedLatencyMs = simulatedLatencyMs
    }

    public var isConnected: Bool {
        connected && !stopped
    }

    public func setConnected(_ value: Bool) {
        connected = value
        if value { stopped = false }
    }

    public func resetEmergencyStop() {
        stopped = false
    }

    public func recordedReceipts() -> [ActionReceipt] {
        history
    }

    public func execute(_ action: HardwareAction) async throws -> ActionReceipt {
        if case .emergencyStop = action {
            stopped = true
            let receipt = ActionReceipt(
                action: action,
                channel: channelName,
                latencyMs: 1,
                accepted: true,
                note: "虚拟硬件已急停"
            )
            history.append(receipt)
            return receipt
        }

        guard connected else { throw HardwareActuatorError.disconnected }
        guard !stopped else { throw HardwareActuatorError.emergencyStopped }

        switch action {
        case let .tap(x, y, _), let .longPress(x, y, _, _):
            guard (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
        case let .swipe(fx, fy, tx, ty, _):
            guard (0.0...1.0).contains(fx), (0.0...1.0).contains(fy),
                  (0.0...1.0).contains(tx), (0.0...1.0).contains(ty) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
        default:
            break
        }

        if simulatedLatencyMs > 0 {
            try? await Task.sleep(for: .milliseconds(simulatedLatencyMs))
        }

        let receipt = ActionReceipt(
            action: action,
            channel: channelName,
            latencyMs: simulatedLatencyMs,
            accepted: true,
            note: "MockActuator 已模拟执行：\(action.summary)"
        )
        history.append(receipt)
        return receipt
    }

    public func emergencyStop() async {
        stopped = true
    }
}

/// 云端 MQTT/HTTPS 动作下发器骨架（对接 ohmydive.dot.cc -> sky-mqtt -> ESP32-S3）
public actor CloudHardwareActuator: HardwareActuator {
    public nonisolated let channelName: String = "cloud-mqtt"
    private let config: CloudConfig
    private let deviceId: String
    private var connected: Bool = false
    private var stopped: Bool = false

    public init(config: CloudConfig = CloudConfig(), deviceId: String) {
        self.config = config
        self.deviceId = deviceId
    }

    public var isConnected: Bool {
        connected && !stopped
    }

    public func markOnline(_ online: Bool) {
        connected = online
        if online { stopped = false }
    }

    public func execute(_ action: HardwareAction) async throws -> ActionReceipt {
        guard connected else { throw HardwareActuatorError.disconnected }
        guard !stopped else { throw HardwareActuatorError.emergencyStopped }

        let url = config.endpoint.appendingPathComponent("v1/devices/\(deviceId)/actions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(action)

        let started = Date()
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw HardwareActuatorError.transportFailure("云端网关返回非 2xx 状态码")
            }
            return ActionReceipt(action: action, channel: channelName, latencyMs: elapsed, accepted: true)
        } catch let error as HardwareActuatorError {
            throw error
        } catch {
            throw HardwareActuatorError.transportFailure(error.localizedDescription)
        }
    }

    public func emergencyStop() async {
        stopped = true
    }
}
