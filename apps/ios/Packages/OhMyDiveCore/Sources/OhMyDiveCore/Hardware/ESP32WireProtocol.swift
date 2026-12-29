import Foundation

/// 屏幕方向：用于把视觉帧归一化坐标映射为 iOS BLE HID 0x0D 固定竖屏参考系，
/// 并在横竖屏切换时主动触发坐标校准失效保护。
public enum ScreenOrientation: String, Codable, Equatable, Sendable, CaseIterable {
    case portrait
    case landscapeLeft
    case landscapeRight
    case portraitUpsideDown

    /// 将当前方向画面内的归一化坐标 (0...1, 0...1) 映射至竖屏 HID 参考系。
    public func toHIDNormalized(x: Double, y: Double) -> (x: Double, y: Double) {
        let cx = min(max(x, 0.0), 1.0)
        let cy = min(max(y, 0.0), 1.0)
        switch self {
        case .portrait:
            return (cx, cy)
        case .portraitUpsideDown:
            return (1.0 - cx, 1.0 - cy)
        case .landscapeLeft:
            return (1.0 - cy, cx)
        case .landscapeRight:
            return (cy, 1.0 - cx)
        }
    }
}

/// ESP32-S3 固件 `dial_app.cpp::publish_status()` 回报的实时硬件状态。
public struct ESP32DeviceStatus: Codable, Equatable, Sendable {
    public let product: String
    public let hardware: String
    public let uiMode: String?
    public let bleConnected: Bool
    public let bleEncrypted: Bool
    public let hidReady: Bool
    public let subTouch: Bool?
    public let subKeyboard: Bool?
    public let subConsumer: Bool?
    public let subMouse: Bool?
    public let gattSubscribed: Bool
    public let emergencyStopped: Bool
    public let wifiConnected: Bool
    public let battery: Int
    public let actionsSent: Int
    public let freeHeap: Int

    public init(
        product: String = "OhMyDive-Click",
        hardware: String = "M5StopWatch-ESP32S3",
        uiMode: String? = nil,
        bleConnected: Bool,
        bleEncrypted: Bool,
        hidReady: Bool,
        subTouch: Bool? = nil,
        subKeyboard: Bool? = nil,
        subConsumer: Bool? = nil,
        subMouse: Bool? = nil,
        gattSubscribed: Bool,
        emergencyStopped: Bool,
        wifiConnected: Bool = false,
        battery: Int = 100,
        actionsSent: Int = 0,
        freeHeap: Int = 0
    ) {
        self.product = product
        self.hardware = hardware
        self.uiMode = uiMode
        self.bleConnected = bleConnected
        self.bleEncrypted = bleEncrypted
        self.hidReady = hidReady
        self.subTouch = subTouch
        self.subKeyboard = subKeyboard
        self.subConsumer = subConsumer
        self.subMouse = subMouse
        self.gattSubscribed = gattSubscribed
        self.emergencyStopped = emergencyStopped
        self.wifiConnected = wifiConnected
        self.battery = battery
        self.actionsSent = actionsSent
        self.freeHeap = freeHeap
    }

    /// 只有蓝牙已连接、链路加密、HID 通道已订阅且未处于物理急停时，硬件才允许注入输入。
    public var isReadyForHIDInput: Bool {
        bleConnected && bleEncrypted && hidReady && !emergencyStopped
    }

    /// 真机验证结论：iPhone 需开启「辅助功能 → 触控 → 辅助触控 (AssistiveTouch)」才会订阅 0x0D 触控通道。
    public var needsAssistiveTouchHint: Bool {
        bleConnected && bleEncrypted && subTouch == false
    }

    public func withEmergencyStopped(_ stopped: Bool) -> ESP32DeviceStatus {
        ESP32DeviceStatus(
            product: product,
            hardware: hardware,
            uiMode: uiMode,
            bleConnected: bleConnected,
            bleEncrypted: bleEncrypted,
            hidReady: hidReady,
            subTouch: subTouch,
            subKeyboard: subKeyboard,
            subConsumer: subConsumer,
            subMouse: subMouse,
            gattSubscribed: gattSubscribed,
            emergencyStopped: stopped,
            wifiConnected: wifiConnected,
            battery: battery,
            actionsSent: actionsSent,
            freeHeap: freeHeap
        )
    }

    enum CodingKeys: String, CodingKey {
        case product
        case hardware = "hw"
        case uiMode = "ui"
        case bleConnected = "ble_connected"
        case bleEncrypted = "ble_encrypted"
        case hidReady = "hid_ready"
        case subTouch = "sub_touch"
        case subKeyboard = "sub_kbd"
        case subConsumer = "sub_consumer"
        case subMouse = "sub_mouse"
        case gattSubscribed = "gatt_sub"
        case emergencyStopped = "emergency_stopped"
        case wifiConnected = "wifi"
        case battery
        case actionsSent = "actions"
        case freeHeap = "heap"
    }
}

/// ESP32-S3 经 BLE GATT Notify (`6E400003-...`) 推送回 iOS 的所有事件类型。
public enum ESP32IncomingEvent: Equatable, Sendable {
    case receipt(id: String, accepted: Bool, latencyMs: Int, note: String)
    case status(ESP32DeviceStatus)
    case emergencyStop(source: String)
    case resumed(source: String)
    case approvalDecision(id: String, decision: ApprovalDecision)
    case bleBondsCleared
}

/// 与 `OhMyDive-ESP32/firmware/overlay/main/apps/ohmydive/action_protocol.h` 逐字段对齐的编解码器。
public enum ESP32WireProtocol {

    /// 将原子动作编码为 ESP32 固件要求的扁平 JSON 文本（附带唯一 `id` 与末尾换行 `\n`）。
    public static func encodeActionFrame(
        _ action: HardwareAction,
        id: String,
        orientation: ScreenOrientation = .portrait
    ) throws -> Data {
        var obj: [String: Any] = ["id": id]
        switch action {
        case let .tap(xNorm, yNorm, label):
            guard (0.0...1.0).contains(xNorm), (0.0...1.0).contains(yNorm) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
            let pt = orientation.toHIDNormalized(x: xNorm, y: yNorm)
            obj["t"] = "tap"
            obj["x"] = pt.x
            obj["y"] = pt.y
            if let label, !label.isEmpty { obj["label"] = label }

        case let .longPress(xNorm, yNorm, durationMs, label):
            guard (0.0...1.0).contains(xNorm), (0.0...1.0).contains(yNorm) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
            let pt = orientation.toHIDNormalized(x: xNorm, y: yNorm)
            obj["t"] = "long_press"
            obj["x"] = pt.x
            obj["y"] = pt.y
            obj["duration_ms"] = max(100, durationMs)
            if let label, !label.isEmpty { obj["label"] = label }

        case let .swipe(fromX, fromY, toX, toY, durationMs):
            guard (0.0...1.0).contains(fromX), (0.0...1.0).contains(fromY),
                  (0.0...1.0).contains(toX), (0.0...1.0).contains(toY) else {
                throw HardwareActuatorError.outOfBoundsCoordinate
            }
            let fromPt = orientation.toHIDNormalized(x: fromX, y: fromY)
            let toPt = orientation.toHIDNormalized(x: toX, y: toY)
            obj["t"] = "swipe"
            obj["x"] = fromPt.x
            obj["y"] = fromPt.y
            obj["to_x"] = toPt.x
            obj["to_y"] = toPt.y
            obj["duration_ms"] = max(60, durationMs)

        case let .typeText(text, _):
            obj["t"] = "type"
            obj["text"] = text

        case let .hotkey(keys):
            guard !keys.isEmpty else {
                throw HardwareActuatorError.transportFailure("空组合键无法下发")
            }
            obj["t"] = "hotkey"
            obj["keys"] = keys

        case .home:
            obj["t"] = "home"

        case .emergencyStop:
            obj["t"] = "emergency_stop"
        }
        return try serializeLine(obj)
    }

    public static func encodeStatusRequest() throws -> Data {
        try serializeLine(["t": "status"])
    }

    public static func encodeCalibrateRequest(id: String) throws -> Data {
        try serializeLine(["t": "calibrate", "id": id])
    }

    public static func encodeResumeRequest() throws -> Data {
        try serializeLine(["t": "resume"])
    }

    public static func encodeEmergencyStopRequest() throws -> Data {
        try serializeLine(["t": "emergency_stop"])
    }

    public static func encodeApprovalPrompt(id: String, appName: String, label: String) throws -> Data {
        try serializeLine([
            "t": "approval",
            "id": id,
            "app": appName,
            "label": label
        ])
    }

    /// 解析单行 ESP32 Notify JSON 文本。无法识别的事件返回 nil。
    public static func decodeEventLine(_ line: String) -> ESP32IncomingEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = raw["t"] as? String else {
            return nil
        }

        switch type {
        case "receipt":
            let id = (raw["id"] as? String) ?? ""
            let accepted = (raw["accepted"] as? Bool) ?? false
            let latency = (raw["latency_ms"] as? Int) ?? Int((raw["latency_ms"] as? Double) ?? 0)
            let note = (raw["note"] as? String) ?? ""
            return .receipt(id: id, accepted: accepted, latencyMs: latency, note: note)

        case "status":
            if let status = try? JSONDecoder().decode(ESP32DeviceStatus.self, from: data) {
                return .status(status)
            }
            return nil

        case "emergency_stop":
            let source = (raw["source"] as? String) ?? "hardware_button"
            return .emergencyStop(source: source)

        case "resumed":
            let source = (raw["source"] as? String) ?? "hardware_button"
            return .resumed(source: source)

        case "approval_decision":
            guard let id = raw["id"] as? String, !id.isEmpty,
                  let rawDecision = raw["decision"] as? String else { return nil }
            let decision: ApprovalDecision
            switch rawDecision {
            case "allow_once", "allowOnce": decision = .allowOnce
            case "user_takeover", "userTakeover": decision = .userTakeover
            default: decision = .denyAndStop
            }
            return .approvalDecision(id: id, decision: decision)

        case "ble_bonds_cleared":
            return .bleBondsCleared

        default:
            return nil
        }
    }

    /// 按 BLE MTU 分片发送字节流，确保任何超长中文/手势 JSON 都能被 ESP32 正确拼接。
    public static func chunkForWrite(_ data: Data, maxChunkBytes: Int) -> [Data] {
        let limit = max(20, maxChunkBytes)
        guard data.count > limit else { return [data] }
        var chunks: [Data] = []
        chunks.reserveCapacity((data.count + limit - 1) / limit)
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + limit)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    private static func serializeLine(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A) // '\n'
        return data
    }
}

/// BLE Notify 换行分帧器：重组任意 MTU 切片，防止半包丢帧或断连残包污染下一次连接。
public struct ESP32LineAssembler: Sendable {
    public static let maxBufferBytes = 4096
    private var buffer = Data()

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func push(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        if buffer.count > Self.maxBufferBytes {
            buffer.removeAll(keepingCapacity: false)
            return []
        }

        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if let str = String(data: lineData, encoding: .utf8) {
                let cleaned = str.trimmingCharacters(in: CharacterSet(charactersIn: "\r \t"))
                if !cleaned.isEmpty {
                    lines.append(cleaned)
                }
            }
        }
        return lines
    }
}
