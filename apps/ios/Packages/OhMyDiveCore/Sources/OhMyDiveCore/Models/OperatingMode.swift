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
        case .digitizer0x0D: return "0x0D 绝对触控（需开辅助触控）"
        case .assistiveMouse: return "标准蓝牙鼠标兼容（AssistiveTouch）"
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
    public var uploadFramesToCloud: Bool

    public init(
        endpoint: URL = URL(string: "https://ohmydive.dot.cc")!,
        mqttHost: String = "ohmydive.dot.cc",
        mqttPort: UInt16 = 8883,
        useTLS: Bool = true,
        uploadFramesToCloud: Bool = false
    ) {
        self.endpoint = endpoint
        self.mqttHost = mqttHost
        self.mqttPort = mqttPort
        self.useTLS = useTLS
        self.uploadFramesToCloud = uploadFramesToCloud
    }

    enum CodingKeys: String, CodingKey {
        case endpoint, mqttHost, mqttPort, useTLS, uploadFramesToCloud
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.endpoint = try c.decodeIfPresent(URL.self, forKey: .endpoint) ?? URL(string: "https://ohmydive.dot.cc")!
        self.mqttHost = try c.decodeIfPresent(String.self, forKey: .mqttHost) ?? "ohmydive.dot.cc"
        self.mqttPort = try c.decodeIfPresent(UInt16.self, forKey: .mqttPort) ?? 8883
        self.useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? true
        self.uploadFramesToCloud = try c.decodeIfPresent(Bool.self, forKey: .uploadFramesToCloud) ?? false
    }
}

/// 端侧直连大模型配置（API Key 单独存在 Keychain，绝不随普通设置明文落盘）。
public struct AIConfig: Codable, Equatable, Sendable {
    public static let defaultBaseURL = "https://api.deepseek.com/v1"
    public static let defaultModel = "deepseek-flash"

    public var baseURL: String
    public var model: String
    public var sendScreenImage: Bool
    public var enabled: Bool

    public init(
        baseURL: String = AIConfig.defaultBaseURL,
        model: String = AIConfig.defaultModel,
        sendScreenImage: Bool = true,
        enabled: Bool = true
    ) {
        self.baseURL = baseURL
        self.model = model
        self.sendScreenImage = sendScreenImage
        self.enabled = enabled
    }

    public var isDeepSeekEndpoint: Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = URL(string: trimmed)?.host?.lowercased() {
            return host == "deepseek.com" || host.hasSuffix(".deepseek.com")
        }
        return trimmed.lowercased().contains("deepseek.com")
    }

    public var isDeepSeekFlashModel: Bool {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "deepseek-flash" || (normalized.contains("deepseek") && normalized.contains("flash"))
    }

    /// DeepSeek Flash (V4.1-Flash) 默认开启高强度思考模式，实时移动端操作需显式关闭思考以降低延迟并避免占用 max_tokens。
    public var shouldDisableDeepSeekThinking: Bool {
        isDeepSeekFlashModel
    }

    public var supportsJSONObjectFormat: Bool {
        isDeepSeekEndpoint || isDeepSeekFlashModel
    }

    public var chatCompletionsURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if normalized.hasSuffix("/chat/completions") {
            return URL(string: normalized)
        }
        return URL(string: "\(normalized)/chat/completions")
    }
}

public struct ScreenNormPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
    }
}

public struct ScreenNormRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2.0 }
    public var midY: Double { y + height / 2.0 }
}

/// 端侧 Apple Vision OCR 识别出的单行屏幕文字与归一化位置（左上角原点，0...1）。
public struct ScreenOCRLine: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let text: String
    public let box: ScreenNormRect
    public let confidence: Float

    public init(
        id: UUID = UUID(),
        text: String,
        box: ScreenNormRect,
        confidence: Float = 1.0
    ) {
        self.id = id
        self.text = text
        self.box = box
        self.confidence = confidence
    }

    public var centerThousandths: (x: Int, y: Int) {
        (
            Int((min(max(box.midX, 0.0), 1.0) * 1000.0).rounded()),
            Int((min(max(box.midY, 0.0), 1.0) * 1000.0).rounded())
        )
    }
}

public enum BLEConnectionPhase: String, Codable, Equatable, Sendable {
    case idle
    case scanning
    case connecting
    case handshaking
    case connected
    case disconnected
    case poweredOff
    case unauthorized
    case unsupported

    public var displayText: String {
        switch self {
        case .idle: return "待扫描"
        case .scanning: return "正在扫描 OhMyDive Click…"
        case .connecting: return "正在连接蓝牙外设…"
        case .handshaking: return "已连上蓝牙，正在握手 HID 状态…"
        case .connected: return "蓝牙与 HID 已就绪"
        case .disconnected: return "蓝牙已断开"
        case .poweredOff: return "系统蓝牙未开启"
        case .unauthorized: return "未授予蓝牙权限"
        case .unsupported: return "当前设备不支持蓝牙"
        }
    }
}

/// 演示模式（Demo）虚拟手机画布实时状态，用于无硬件体验和 App Store 2.1 审核演示。
public struct DemoCanvasState: Equatable, Sendable {
    public var currentScreenTitle: String
    public var lastTapPoint: ScreenNormPoint?
    public var lastActionBadge: String
    public var typedBuffer: String
    public var highlightPaymentButton: Bool
    public var rippleSequence: Int
    public var actionLog: [String]

    public init(
        currentScreenTitle: String = "iPhone 主屏幕（演示画布）",
        lastTapPoint: ScreenNormPoint? = nil,
        lastActionBadge: String = "等待演示指令",
        typedBuffer: String = "",
        highlightPaymentButton: Bool = false,
        rippleSequence: Int = 0,
        actionLog: [String] = []
    ) {
        self.currentScreenTitle = currentScreenTitle
        self.lastTapPoint = lastTapPoint
        self.lastActionBadge = lastActionBadge
        self.typedBuffer = typedBuffer
        self.highlightPaymentButton = highlightPaymentButton
        self.rippleSequence = rippleSequence
        self.actionLog = actionLog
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
