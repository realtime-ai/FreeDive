import Foundation

/// App Store 合规三模架构：
/// - copilot: 纯软件零硬件，ReplayKit 看屏 + 语音/文字分步指引（App Store 独立可用核心）
/// - hardware: 接入 ESP32-S3 标准 BLE HID 外设，支持安全护栏下的自动操作
/// - demo: 内置虚拟硬件仿真器，用于无硬件尝鲜与 App Store 审核测试
public enum OperatingMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case copilot
    case hardware
    case demo

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .copilot: return "副驾模式"
        case .hardware: return "ESP32 伴侣"
        case .demo: return "Demo 演示"
        }
    }

    public var subtitle: String {
        switch self {
        case .copilot: return "无需硬件 · 实时看懂你的屏幕并语音分步指引"
        case .hardware: return "BLE HID 0x0D 已就绪 · 支持绝对坐标自动操作"
        case .demo: return "内置虚拟硬件 · 完整体验看屏、点击与高危审批闭环"
        }
    }

    public var supportsAutomatedInput: Bool {
        self == .hardware || self == .demo
    }
}

public enum TextInputStrategy: String, Codable, CaseIterable, Sendable, Identifiable {
    case hidUnicode = "hid_unicode"
    case customKeyboard = "custom_keyboard"
    case pasteboard = "pasteboard"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hidUnicode: return "HID Unicode 优先（免剪贴板）"
        case .customKeyboard: return "自定义输入法扩展（最稳中文）"
        case .pasteboard: return "剪贴板粘贴（Cmd+V 兜底）"
        }
    }
}

public enum HIDTouchMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case digitizer0x0D = "digitizer_0x0d"
    case assistiveMouse = "assistive_mouse"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .digitizer0x0D: return "0x0D 绝对多点触控（需开缩放 1×）"
        case .assistiveMouse: return "标准蓝牙鼠标兼容（需开 AssistiveTouch）"
        }
    }
}

public enum SafetyLevel: String, Codable, CaseIterable, Sendable, Identifiable {
    case highRiskOnly = "high_risk_only"
    case everyAction = "every_action"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .highRiskOnly: return "高危动作必问（支付/删除/密码）"
        case .everyAction: return "每一步点击前都确认"
        }
    }
}

public struct CloudConfig: Codable, Equatable, Sendable {
    public var endpoint: URL
    public var mqttHost: String
    public var mqttPort: UInt16
    public var useTLS: Bool

    public init(
        endpoint: URL = URL(string: "https://ohmydive.dot.cc")!,
        mqttHost: String = "ohmydive.dot.cc",
        mqttPort: UInt16 = 8883,
        useTLS: Bool = true
    ) {
        self.endpoint = endpoint
        self.mqttHost = mqttHost
        self.mqttPort = mqttPort
        self.useTLS = useTLS
    }
}

public struct ScreenShareMetrics: Codable, Equatable, Sendable {
    public var isBroadcasting: Bool
    public var memoryMB: Double
    public var framesSent: Int
    public var framesSkippedStatic: Int
    public var lastFrameAt: Date?
    public var width: Int
    public var height: Int

    public init(
        isBroadcasting: Bool = false,
        memoryMB: Double = 0,
        framesSent: Int = 0,
        framesSkippedStatic: Int = 0,
        lastFrameAt: Date? = nil,
        width: Int = 0,
        height: Int = 0
    ) {
        self.isBroadcasting = isBroadcasting
        self.memoryMB = memoryMB
        self.framesSent = framesSent
        self.framesSkippedStatic = framesSkippedStatic
        self.lastFrameAt = lastFrameAt
        self.width = width
        self.height = height
    }
}

public struct HardwareStatus: Codable, Equatable, Sendable {
    public var isConnected: Bool
    public var deviceName: String
    public var channel: String
    public var batteryPercent: Int?
    public var isUSBPowered: Bool
    public var latencyMs: Int?
    public var touchMode: HIDTouchMode
    public var isCalibrated: Bool

    public init(
        isConnected: Bool = false,
        deviceName: String = "OhMyDive Click (ESP32-S3)",
        channel: String = "待配对",
        batteryPercent: Int? = nil,
        isUSBPowered: Bool = false,
        latencyMs: Int? = nil,
        touchMode: HIDTouchMode = .digitizer0x0D,
        isCalibrated: Bool = false
    ) {
        self.isConnected = isConnected
        self.deviceName = deviceName
        self.channel = channel
        self.batteryPercent = batteryPercent
        self.isUSBPowered = isUSBPowered
        self.latencyMs = latencyMs
        self.touchMode = touchMode
        self.isCalibrated = isCalibrated
    }
}
