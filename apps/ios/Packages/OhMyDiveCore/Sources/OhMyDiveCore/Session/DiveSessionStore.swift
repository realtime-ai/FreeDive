import Foundation
import LiveHarness
import Observation

public struct SkillItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var icon: String
    public var title: String
    public var summary: String
    public var prompt: String
    public var requiresHardware: Bool
    public var isCustom: Bool

    public init(
        id: UUID = UUID(),
        icon: String,
        title: String,
        summary: String,
        prompt: String,
        requiresHardware: Bool,
        isCustom: Bool = false
    ) {
        self.id = id
        self.icon = icon
        self.title = title
        self.summary = summary
        self.prompt = prompt
        self.requiresHardware = requiresHardware
        self.isCustom = isCustom
    }

    public static let defaultCatalog: [SkillItem] = [
        SkillItem(
            icon: "doc.text.magnifyingglass",
            title: "长文与网页速读",
            summary: "看屏自动提炼 3 条核心结论与风险点",
            prompt: "总结当前屏幕里的核心结论，并列出需要注意的细节",
            requiresHardware: false
        ),
        SkillItem(
            icon: "globe",
            title: "外语界面实时讲解",
            summary: "看懂外语 App 设置项并一步步指出该点哪",
            prompt: "翻译并讲解当前界面每个选项的作用，告诉我应该点哪一个",
            requiresHardware: false
        ),
        SkillItem(
            icon: "calendar.badge.plus",
            title: "屏幕日程一键入历",
            summary: "识别聊天/邮件中的会议时间并通过快捷指令建日程",
            prompt: "识别当前屏幕里的会议时间、地点和主题，帮我生成日程提醒",
            requiresHardware: false
        ),
        SkillItem(
            icon: "note.text.badge.plus",
            title: "新建备忘录并写入要点",
            summary: "自动打开备忘录新建条目并输入中文清单",
            prompt: "在备忘录新建“购物清单”，写入：牛奶、鸡蛋、咖啡",
            requiresHardware: true
        ),
        SkillItem(
            icon: "cup.and.saucer.fill",
            title: "常喝咖啡快捷下单",
            summary: "自动点选常购饮品，到付款按钮前强制暂停等待确认",
            prompt: "帮我点一杯少冰美式，到确认支付前停下等我确认",
            requiresHardware: true
        ),
        SkillItem(
            icon: "list.clipboard",
            title: "跨 App 表单填写助手",
            summary: "读取当前页面信息并经 HID Unicode 自动填入目标表单",
            prompt: "提取当前页面的联系人与收货地址并填入下方表单",
            requiresHardware: true
        )
    ]
}

public enum StepState: String, Codable, Equatable, Sendable {
    case pending
    case running
    case waitingApproval
    case done
    case cancelled
}

public struct PlanStep: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var detail: String
    public var state: StepState
    public var action: HardwareAction?
    public var targetApp: String
    public var targetLabel: String?
    public var latencyMs: Int?

    public init(
        id: UUID = UUID(),
        title: String,
        detail: String,
        state: StepState = .pending,
        action: HardwareAction? = nil,
        targetApp: String = "iOS",
        targetLabel: String? = nil,
        latencyMs: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.state = state
        self.action = action
        self.targetApp = targetApp
        self.targetLabel = targetLabel
        self.latencyMs = latencyMs
    }
}

public struct TaskPlan: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var mode: OperatingMode
    public var steps: [PlanStep]
    public var isFinished: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        mode: OperatingMode,
        steps: [PlanStep],
        isFinished: Bool = false
    ) {
        self.id = id
        self.title = title
        self.mode = mode
        self.steps = steps
        self.isFinished = isFinished
    }

    public var completedCount: Int {
        steps.filter { $0.state == .done }.count
    }
}

public struct ChatEntry: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
        case system
    }

    public let id: UUID
    public let role: Role
    public var text: String
    public let timestamp: Date

    public init(id: UUID = UUID(), role: Role, text: String, timestamp: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
    }
}

public struct CalibrationStatus: Equatable, Sendable {
    public var targetX: Double
    public var targetY: Double
    public var lastHitOffsetPx: Double?
    public var lastLatencyMs: Int?
    public var passed: Bool

    public init(
        targetX: Double = 0.5,
        targetY: Double = 0.5,
        lastHitOffsetPx: Double? = nil,
        lastLatencyMs: Int? = nil,
        passed: Bool = false
    ) {
        self.targetX = targetX
        self.targetY = targetY
        self.lastHitOffsetPx = lastHitOffsetPx
        self.lastLatencyMs = lastLatencyMs
        self.passed = passed
    }
}

/// 驱动整个 OhMyDive iOS App 的核心状态机。
@Observable
@MainActor
public final class DiveSessionStore {
    public static let apiKeySecretAccount = "ai_api_key"
    private static let urgentVoiceStopKeywords = ["停止", "急停", "停下", "别动", "取消任务", "stop", "abort"]

    public var mode: OperatingMode = .copilot {
        didSet {
            syncHardwareStatusForMode()
            if mode == .demo {
                resetDemoCanvas()
            }
        }
    }
    public var cloudConfig = CloudConfig() {
        didSet { persistPreferencesIfReady() }
    }
    public var aiConfig = AIConfig() {
        didSet { persistPreferencesIfReady() }
    }
    public var safetyLevel: SafetyLevel = .highRiskOnly {
        didSet { persistPreferencesIfReady() }
    }
    public var textInputStrategy: TextInputStrategy = .hidUnicode {
        didSet { persistPreferencesIfReady() }
    }
    public var darkThemePreferred: Bool = true {
        didSet { persistPreferencesIfReady() }
    }

    // 隐私同意状态（App Store Guideline 5.1.2：未同意前禁止拉起系统屏幕共享）
    public var hasAcceptedScreenPrivacyConsent: Bool = false {
        didSet { persistPreferencesIfReady() }
    }
    public var showPrivacyConsentSheet: Bool = false
    public private(set) var pendingNativeScreenShareAfterConsent: Bool = false
    public var showSettingsSheet: Bool = false

    /// 供 iOS 27+ 主 App 注入原生能力回调（ScreenCaptureKit / CoreBluetooth / Speech / ActivityKit）；
    /// 未注入时（例如单元测试或 macOS 预览）安全降级为本地状态，方便无真机联调。
    public var onRequestNativeScreenShareStart: (() -> Void)?
    public var onRequestNativeScreenShareStop: (() -> Void)?
    public var onRequestBLEScan: (() -> Void)?
    public var onRequestVoiceStart: (() -> Void)?
    public var onRequestVoiceStop: (() -> Void)?
    public var onLiveActivitySync: ((SharedLiveActivitySnapshot) -> Void)?

    // 实时屏幕与视觉识别状态
    public var screenMetrics = ScreenShareMetrics()
    public private(set) var screenShareEpoch: UInt64 = 0
    public private(set) var observationSequence: UInt64 = 0
    public private(set) var latestOCRObservationSequence: UInt64? = nil
    public var awaitingFreshObservation: Bool = false
    public var latestFrameJPEG: Data? {
        didSet {
            if latestFrameJPEG != oldValue {
                observationSequence &+= 1
                if latestOCRObservationSequence != observationSequence {
                    latestScreenText = []
                    latestOCRObservationSequence = nil
                }
            }
        }
    }
    public var latestFrameHash: UInt64 = 0 {
        didSet {
            if latestFrameHash != oldValue {
                observationSequence &+= 1
                if latestOCRObservationSequence != observationSequence {
                    latestScreenText = []
                    latestOCRObservationSequence = nil
                }
            }
        }
    }
    public var latestScreenText: [ScreenOCRLine] = [] {
        didSet {
            if latestScreenText.isEmpty {
                latestOCRObservationSequence = nil
            } else {
                latestOCRObservationSequence = observationSequence
            }
        }
    }

    /// 与当前最新屏幕帧严格对齐的 OCR 文字；换帧后未完成新 OCR 前绝不回传旧页文字。
    public var activeFrameScreenText: [ScreenOCRLine] {
        if !hasLiveScreenFrame {
            return latestScreenText
        }
        guard latestOCRObservationSequence == observationSequence else {
            return []
        }
        return latestScreenText
    }

    /// 是否持有当前有效屏幕观测（硬件模式执行前必须满足此门禁）。
    public var hasLiveScreenFrame: Bool {
        if let jpeg = latestFrameJPEG, !jpeg.isEmpty { return true }
        return latestFrameHash != 0
    }

    // 硬件、校准与演示画布状态
    public var hardwareStatus = HardwareStatus() {
        didSet {
            if hardwareStatus.touchMode != oldValue.touchMode {
                persistPreferencesIfReady()
            }
        }
    }
    public var blePhase: BLEConnectionPhase = .idle
    public var latestESP32Status: ESP32DeviceStatus?
    public var calibration = CalibrationStatus()
    public var demoCanvas = DemoCanvasState()

    // 语音与执行状态
    public var isVoiceListening: Bool = false
    public var voiceTranscript: String = ""
    public var voiceError: String?
    public var isExecuting: Bool = false
    public var isPlanning: Bool = false
    public var isTestingAIConnection: Bool = false
    public var hasAPIKey: Bool = false
    public var lastPlanSource: PlanSource = .offlineDemo
    public var statusBanner: String?

    // 真实 ESP32 伴侣硬件与 LiveHarness 共享状态
    public private(set) var harness = MobileHarnessCoordinator()
    public private(set) var lastStepCapabilities: StepCapabilities = .guide
    public var hardwareEmergencyStopped: Bool = false
    public var hardwareHIDReady: Bool = false
    public var hardwareEncrypted: Bool = false
    public var currentOrientation: ScreenOrientation = .portrait

    // 对话、任务与高危审批
    public var messages: [ChatEntry] = []
    public var activePlan: TaskPlan?
    public var pendingApproval: ApprovalRequest?
    public var skills: [SkillItem] = SkillItem.defaultCatalog

    private var actuator: any HardwareActuator
    private var esp32Actuator: ESP32TransportActuator?
    private var hasCustomHardwareActuator: Bool = false
    private let mockActuator: MockHardwareActuator
    private let bridge: AppGroupBridge
    private let preferencesStore: any PreferencesStoring
    private let secretStore: any SecretStoring
    private let planner: any MobilePlanning
    private let textRecognizer: any ScreenTextRecognizing
    private struct ScreenObservationSnapshot: Equatable, Sendable {
        let sequence: UInt64
        let frameHash: UInt64
        let jpegBytes: Data?
        let ocrTexts: [String]
        let shareEpoch: UInt64
    }

    private var pausedStepIndex: Int?
    private var activeTurnGeneration: UInt64 = 0
    private var activeGoalText: String = ""
    private var pendingPlanReply: String?
    private var activePlanObservation: ScreenObservationSnapshot?
    private var activePlanHasExecutedHardwareAction: Bool = false
    private var pendingApprovalObservation: ScreenObservationSnapshot?
    private var lastHardwareExecutedObservation: ScreenObservationSnapshot?
    private var forceApprovalNextStep: Bool = false
    private var isHydrating: Bool = true
    private var activeOCRTask: Task<Void, Never>?
    private var pendingOCRRequest: (jpeg: Data, epoch: UInt64, frameSeq: UInt64)?
    private var syntheticStepHashCounter: UInt64 = 1

    private func clearScreenObservationCache(cancelHardwareApproval: Bool = false) {
        pendingOCRRequest = nil
        activeOCRTask?.cancel()
        activeOCRTask = nil
        latestFrameJPEG = nil
        latestFrameHash = 0
        latestScreenText = []
        latestOCRObservationSequence = nil
        activePlanObservation = nil
        pendingApprovalObservation = nil
        awaitingFreshObservation = false
        if cancelHardwareApproval, mode == .hardware, pendingApproval != nil {
            pendingApproval = nil
            pausedStepIndex = nil
            isExecuting = false
        }
    }

    /// 硬件下发前的最终同步复核（位于所有 `await` 之后、调用 `runner.execute` 之前，杜绝 TOCTOU 窗口）。
    private func validateHardwareDispatch(
        generation: UInt64,
        expectedObservation: ScreenObservationSnapshot?
    ) -> String? {
        guard generation == activeTurnGeneration else { return "任务已切换或中止" }
        guard mode == .hardware else { return "当前已退出硬件模式" }
        guard !hardwareEmergencyStopped else { return "硬件处于急停锁定状态" }
        guard lastPlanSource == .remoteLLM else { return "离线演示回退禁止下发物理硬件" }
        guard hasLiveScreenFrame else { return "当前未收到实时屏幕画面或已停止共享，已拒绝盲操作" }
        guard let expected = expectedObservation else { return "当前计划未绑定有效屏幕观测，已拒绝执行" }
        guard captureObservationSnapshot() == expected else {
            return "等待期间屏幕画面或共享会话已变化，原规划坐标已作废"
        }
        return nil
    }

    private func captureObservationSnapshot() -> ScreenObservationSnapshot {
        ScreenObservationSnapshot(
            sequence: observationSequence,
            frameHash: latestFrameHash,
            jpegBytes: latestFrameJPEG,
            ocrTexts: activeFrameScreenText.map(\.text),
            shareEpoch: screenShareEpoch
        )
    }

    /// 供 ScreenCaptureKit 启动或切换采集源前生成新一轮会话代次，立即清空旧源画面并丢弃旧源迟到帧。
    @discardableResult
    public func beginScreenShareEpoch() -> UInt64 {
        screenShareEpoch &+= 1
        clearScreenObservationCache(cancelHardwareApproval: true)
        return screenShareEpoch
    }

    /// 供正式 iOS App 启动时创建带 UserDefaults + Keychain 持久化的会话实例。
    public static func makePersistent() -> DiveSessionStore {
        DiveSessionStore(
            preferencesStore: UserDefaultsPreferencesStore(),
            secretStore: KeychainSecretStore()
        )
    }

    public init(
        actuator: (any HardwareActuator)? = nil,
        bridge: AppGroupBridge = AppGroupBridge(),
        preferencesStore: any PreferencesStoring = InMemoryPreferencesStore(),
        secretStore: any SecretStoring = InMemorySecretStore(),
        planner: any MobilePlanning = HybridMobilePlanner(),
        textRecognizer: any ScreenTextRecognizing = AppleVisionTextRecognizer()
    ) {
        let fallbackMock = MockHardwareActuator(connected: true, simulatedLatencyMs: 22)
        self.mockActuator = fallbackMock
        if let actuator {
            self.actuator = actuator
            self.hasCustomHardwareActuator = true
            self.esp32Actuator = actuator as? ESP32TransportActuator
        } else {
            self.actuator = fallbackMock
        }
        self.bridge = bridge
        self.preferencesStore = preferencesStore
        self.secretStore = secretStore
        self.planner = planner
        self.textRecognizer = textRecognizer

        hydrateFromPersistence()
        self.isHydrating = false
        syncHardwareStatusForMode()
    }

    // MARK: - Persistence & API Key Management

    private func hydrateFromPersistence() {
        if let saved = preferencesStore.load() {
            hasAcceptedScreenPrivacyConsent = saved.hasAcceptedScreenPrivacyConsent
            cloudConfig = saved.cloudConfig
            aiConfig = saved.aiConfig
            safetyLevel = saved.safetyLevel
            textInputStrategy = saved.textInputStrategy
            hardwareStatus.touchMode = saved.touchMode
            darkThemePreferred = saved.darkThemePreferred
            if !saved.customSkills.isEmpty {
                skills = saved.customSkills + SkillItem.defaultCatalog
            }
        }
        hasAPIKey = (secretStore.loadSecret(account: Self.apiKeySecretAccount) != nil)
    }

    private func persistPreferencesIfReady() {
        guard !isHydrating else { return }
        let snapshot = PersistedAppPreferences(
            hasAcceptedScreenPrivacyConsent: hasAcceptedScreenPrivacyConsent,
            cloudConfig: cloudConfig,
            aiConfig: aiConfig,
            safetyLevel: safetyLevel,
            textInputStrategy: textInputStrategy,
            touchMode: hardwareStatus.touchMode,
            darkThemePreferred: darkThemePreferred,
            customSkills: skills.filter(\.isCustom)
        )
        preferencesStore.save(snapshot)
    }

    public func saveAPIKey(_ rawKey: String) throws {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try clearAPIKey()
            return
        }
        try secretStore.saveSecret(trimmed, account: Self.apiKeySecretAccount)
        hasAPIKey = true
        statusBanner = "API Key 已加密保存至系统钥匙串"
    }

    public func clearAPIKey() throws {
        try secretStore.deleteSecret(account: Self.apiKeySecretAccount)
        hasAPIKey = false
        statusBanner = "已清除钥匙串中的 API Key，已切回端侧离线模式"
    }

    public func testAIConnection() async -> String {
        guard let key = secretStore.loadSecret(account: Self.apiKeySecretAccount), !key.isEmpty else {
            let msg = PlannerConnectionError.missingAPIKey.localizedDescription
            statusBanner = msg
            return msg
        }
        isTestingAIConnection = true
        defer { isTestingAIConnection = false }
        do {
            let reply = try await planner.testConnection(config: aiConfig, apiKey: key)
            statusBanner = reply
            return reply
        } catch {
            let msg = error.localizedDescription
            statusBanner = msg
            return msg
        }
    }

    public func dismissStatusBanner() {
        statusBanner = nil
    }

    // MARK: - Hardware & BLE Lifecycle

    public func attachHardwareActuator(_ newActuator: any HardwareActuator, deviceName: String = "OhMyDive Click (ESP32-S3)") {
        self.actuator = newActuator
        self.hasCustomHardwareActuator = true
        self.esp32Actuator = newActuator as? ESP32TransportActuator
        self.mode = .hardware
        self.blePhase = .connected
        self.hardwareStatus = HardwareStatus(
            isConnected: true,
            deviceName: deviceName,
            channel: newActuator.channelName,
            batteryPercent: nil,
            isUSBPowered: true,
            latencyMs: 18,
            touchMode: hardwareStatus.touchMode,
            isCalibrated: hardwareStatus.isCalibrated
        )
    }

    /// 绑定真实 M5Stack StopWatch (ESP32-S3) 执行器，并将蓝牙状态、物理急停、A 键放行与断连恢复接入会话。
    public func attachESP32Actuator(
        _ esp32: ESP32TransportActuator,
        deviceName: String = "OhMyDive Click (ESP32-S3)"
    ) async {
        self.actuator = esp32
        self.esp32Actuator = esp32
        self.hasCustomHardwareActuator = true
        self.hardwareStatus.deviceName = deviceName
        self.hardwareStatus.channel = esp32.channelName

        await esp32.setLifecycleHandler { [weak self] event in
            Task { @MainActor in
                await self?.handleESP32LifecycleEvent(event)
            }
        }
        if let st = await esp32.currentStatus {
            await handleESP32LifecycleEvent(.statusUpdated(st))
        }
        syncHardwareStatusForMode()
    }

    public func updateBLEPhase(_ phase: BLEConnectionPhase, banner: String? = nil) {
        blePhase = phase
        if phase == .poweredOff || phase == .unauthorized || phase == .unsupported {
            hardwareStatus.isConnected = false
            hardwareStatus.channel = phase.displayText
        } else if phase == .scanning || phase == .connecting || phase == .handshaking {
            if !hardwareStatus.isConnected {
                hardwareStatus.channel = phase.displayText
            }
        }
        if let banner, !banner.isEmpty {
            statusBanner = banner
        }
    }

    public func requestBLEScan() {
        if let onRequestBLEScan {
            blePhase = .scanning
            statusBanner = "正在扫描/回连蓝牙设备「OhMyDive Click」…"
            onRequestBLEScan()
        } else {
            statusBanner = "当前运行在预览模式，请开启下方 Demo 模拟器或连接真机蓝牙。"
        }
    }

    public func resumeHardwareEmergencyStop() async {
        guard let esp32 = esp32Actuator else {
            hardwareEmergencyStopped = false
            await mockActuator.resetEmergencyStop()
            statusBanner = "已解除急停状态"
            return
        }
        do {
            try await esp32.resumeFromEmergencyStop()
            hardwareEmergencyStopped = false
            statusBanner = "已向 StopWatch 发送解除急停指令"
        } catch {
            statusBanner = error.localizedDescription
        }
    }

    public func updateScreenOrientation(_ orientation: ScreenOrientation) async {
        currentOrientation = orientation
        await esp32Actuator?.setOrientation(orientation)
    }

    private func handleESP32LifecycleEvent(_ event: ESP32ActuatorLifecycleEvent) async {
        switch event {
        case let .statusUpdated(st):
            latestESP32Status = st
            hardwareEncrypted = st.bleEncrypted
            hardwareHIDReady = st.hidReady
            hardwareEmergencyStopped = st.emergencyStopped
            hardwareStatus.isConnected = st.bleConnected && st.hidReady
            hardwareStatus.batteryPercent = st.battery
            hardwareStatus.channel = st.isReadyForHIDInput ? "BLE HID 0x0D + GATT" : (st.bleConnected ? "已连蓝牙 · 待配对 HID" : "未连接")
            blePhase = st.isReadyForHIDInput ? .connected : (st.bleConnected ? .handshaking : .disconnected)
            if st.isReadyForHIDInput && mode == .copilot {
                mode = .hardware
            }
            if st.emergencyStopped {
                statusBanner = "StopWatch 当前处于物理急停锁定状态，请按蓝色 B 键或点击解除急停"
            } else if st.needsAssistiveTouchHint {
                statusBanner = "StopWatch 已连上，请在 iPhone「设置 → 辅助功能 → 触控 → 辅助触控」开启开关以启用 0x0D 绝对触控。"
            } else if st.isReadyForHIDInput,
                      let currentBanner = statusBanner,
                      currentBanner.contains("蓝牙连接已断开")
                        || currentBanner.contains("正在扫描")
                        || currentBanner.contains("握手超时")
                        || currentBanner.contains("急停") {
                statusBanner = calibration.passed
                    ? "OhMyDive Click 已连接就绪"
                    : "OhMyDive Click 已重新连接，请确认屏幕校准后启用物理控制"
            }

        case let .physicalEmergencyStop(source):
            latestESP32Status = latestESP32Status?.withEmergencyStopped(true)
            blePhase = .handshaking
            guard !hardwareEmergencyStopped || isExecuting else { return }
            hardwareEmergencyStopped = true
            let reason = source == "hardware_button"
                ? "已在 StopWatch 按下蓝色 B 键物理急停，所有硬件输出已锁死。"
                : "收到 ESP32 急停事件，任务已中止。"
            await stopCurrentSession(reason: reason, sendToActuator: false, markHardwareStopped: true)

        case .physicalResumed:
            hardwareEmergencyStopped = false
            latestESP32Status = latestESP32Status?.withEmergencyStopped(false)
            if latestESP32Status?.isReadyForHIDInput == true {
                blePhase = .connected
            }
            statusBanner = "StopWatch 已解除急停，恢复待命"

        case let .physicalApprovalDecision(id, decision):
            if let pending = pendingApproval, pending.id.uuidString == id {
                await resolveApproval(decision)
            }

        case let .disconnected(cancelledCount):
            latestESP32Status = nil
            blePhase = .disconnected
            hardwareEncrypted = false
            hardwareHIDReady = false
            hardwareStatus.isConnected = false
            hardwareStatus.isCalibrated = false
            hardwareStatus.latencyMs = nil
            hardwareStatus.channel = "蓝牙已断开"
            calibration.passed = false
            if isExecuting || cancelledCount > 0 {
                await stopCurrentSession(
                    reason: "与 ESP32 StopWatch 蓝牙连接断开，已中止当前任务（绝不自动重放未确认动作）。",
                    sendToActuator: false,
                    markHardwareStopped: false
                )
            } else {
                statusBanner = "与 ESP32 StopWatch 蓝牙连接已断开，重连后需重新确认校准"
            }

        case let .calibrationChanged(passed, _, reason):
            calibration.passed = passed
            hardwareStatus.isCalibrated = passed
            statusBanner = reason
        }
    }

    // MARK: - Screen Share & Vision OCR

    /// 请求开启屏幕共享：首次必须先走隐私同意页（Guideline 5.1.2）
    @discardableResult
    public func requestStartScreenShare() -> Bool {
        guard hasAcceptedScreenPrivacyConsent else {
            showPrivacyConsentSheet = true
            return false
        }
        if let onRequestNativeScreenShareStart {
            onRequestNativeScreenShareStart()
        } else {
            startScreenShareSession()
        }
        return true
    }

    public func acceptPrivacyConsentAndStartShare(deferNativeStart: Bool = false) {
        hasAcceptedScreenPrivacyConsent = true
        showPrivacyConsentSheet = false
        if deferNativeStart {
            pendingNativeScreenShareAfterConsent = true
            return
        }
        pendingNativeScreenShareAfterConsent = false
        if let onRequestNativeScreenShareStart {
            onRequestNativeScreenShareStart()
        } else {
            startScreenShareSession()
        }
    }

    /// 在隐私说明 Sheet 完整退场后（`onDismiss`）再拉起系统屏幕共享选择器，避免与 SwiftUI Sheet 退场动画冲突导致系统弹窗被吞。
    public func consumePendingScreenShareAfterConsent() {
        guard pendingNativeScreenShareAfterConsent else { return }
        pendingNativeScreenShareAfterConsent = false
        if let onRequestNativeScreenShareStart {
            onRequestNativeScreenShareStart()
        } else {
            startScreenShareSession()
        }
    }

    public func requestStopScreenShare() {
        if let onRequestNativeScreenShareStop {
            onRequestNativeScreenShareStop()
        } else {
            stopScreenShareSession()
        }
    }

    public func startScreenShareSession() {
        clearScreenObservationCache(cancelHardwareApproval: true)
        screenMetrics = ScreenShareMetrics(
            isBroadcasting: true,
            memoryMB: 0,
            framesSent: 0,
            framesSkippedStatic: 0,
            lastFrameAt: nil,
            width: 540,
            height: 1170
        )
        statusBanner = "已开启 ScreenCaptureKit 进程内看屏"
    }

    public func recordCapturedFrame(
        sent: Bool,
        width: Int,
        height: Int,
        jpegData: Data? = nil,
        frameHash: UInt64? = nil,
        shareEpoch: UInt64? = nil
    ) {
        if let shareEpoch {
            guard shareEpoch == screenShareEpoch, screenMetrics.isBroadcasting else {
                return
            }
        }
        screenMetrics.isBroadcasting = true
        screenMetrics.width = width
        screenMetrics.height = height
        if sent {
            screenMetrics.framesSent += 1
            screenMetrics.lastFrameAt = Date()
            if let frameHash {
                latestFrameHash = frameHash
            }
            if let jpegData, !jpegData.isEmpty {
                // 新帧到达后立即作废上一帧的 OCR 缓存，确保在当前帧 OCR 完成前不会把旧文字混入新图；
                // 使用单飞合并队列避免高频刷新反复取消在途 Vision 任务导致 OCR 长期饥饿
                latestScreenText = []
                latestOCRObservationSequence = nil
                latestFrameJPEG = jpegData
                scheduleOnDeviceOCR(for: jpegData, epoch: screenShareEpoch, frameSeq: observationSequence)
            }
        } else {
            screenMetrics.framesSkippedStatic += 1
        }
    }

    public func updateScreenOCR(_ lines: [ScreenOCRLine], forObservationSequence expectedSequence: UInt64? = nil) {
        if let expectedSequence, expectedSequence != observationSequence {
            return
        }
        let ordered = ScreenOCRFormatter.inReadingOrder(lines)
        latestScreenText = ordered
        latestOCRObservationSequence = ordered.isEmpty ? nil : observationSequence
    }

    private func scheduleOnDeviceOCR(for jpegData: Data, epoch: UInt64, frameSeq: UInt64) {
        if activeOCRTask != nil {
            pendingOCRRequest = (jpegData, epoch, frameSeq)
            return
        }
        startOnDeviceOCRTask(jpegData: jpegData, epoch: epoch, frameSeq: frameSeq)
    }

    private func startOnDeviceOCRTask(jpegData: Data, epoch: UInt64, frameSeq: UInt64) {
        let recognizer = textRecognizer
        activeOCRTask = Task { [weak self] in
            let recognized = await recognizer.recognizeText(inJPEG: jpegData)
            await MainActor.run {
                guard let self else { return }
                self.activeOCRTask = nil
                guard !Task.isCancelled else { return }
                // 停止共享、切换采集源或已到达新帧时，丢弃旧帧 OCR 回调，防止旧页文字回灌
                if self.screenShareEpoch == epoch,
                   self.latestFrameJPEG != nil,
                   self.observationSequence == frameSeq {
                    self.updateScreenOCR(recognized, forObservationSequence: frameSeq)
                }
                if let next = self.pendingOCRRequest {
                    self.pendingOCRRequest = nil
                    if self.screenShareEpoch == next.epoch,
                       self.latestFrameJPEG != nil,
                       self.observationSequence == next.frameSeq {
                        self.startOnDeviceOCRTask(
                            jpegData: next.jpeg,
                            epoch: next.epoch,
                            frameSeq: next.frameSeq
                        )
                    }
                }
            }
        }
    }

    public func stopScreenShareSession() {
        screenShareEpoch &+= 1
        screenMetrics.isBroadcasting = false
        screenMetrics.memoryMB = 0
        clearScreenObservationCache(cancelHardwareApproval: true)
        statusBanner = "已停止屏幕共享，已清空屏幕画面缓存"
    }

    // MARK: - Voice Input & Urgent Voice Stop

    public func toggleVoiceInput() {
        if isVoiceListening {
            stopVoiceInput(commitTranscript: true)
        } else {
            voiceError = nil
            voiceTranscript = ""
            if let onRequestVoiceStart {
                isVoiceListening = true
                onRequestVoiceStart()
            } else {
                isVoiceListening = true
                statusBanner = "当前为预览环境，真机将调用 Apple 语音识别实时听写"
            }
        }
    }

    public func stopVoiceInput(commitTranscript: Bool = false) {
        let spoken = voiceTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        isVoiceListening = false
        onRequestVoiceStop?()
        if commitTranscript, !spoken.isEmpty {
            voiceTranscript = ""
            Task { await submitUserPrompt(spoken) }
        }
    }

    public func handleVoicePartialTranscript(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceTranscript = trimmed
        guard !trimmed.isEmpty, isExecuting else { return }
        let lower = trimmed.lowercased()
        if Self.urgentVoiceStopKeywords.contains(where: { lower.contains($0) }) {
            voiceTranscript = ""
            isVoiceListening = false
            onRequestVoiceStop?()
            await emergencyStopAll(reason: "听到你的语音急停指令「\(trimmed)」，任务已立刻中止。")
        }
    }

    public func commitVoiceTranscript(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceTranscript = ""
        isVoiceListening = false
        guard !trimmed.isEmpty else { return }
        await submitUserPrompt(trimmed)
    }

    public func reportVoiceError(_ message: String) {
        isVoiceListening = false
        voiceError = message
        statusBanner = message
    }

    // MARK: - Skills & Calibration

    public func addCustomSkill(title: String, prompt: String, requiresHardware: Bool) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedPrompt.isEmpty else { return }
        skills.insert(
            SkillItem(
                icon: "sparkles",
                title: trimmedTitle,
                summary: trimmedPrompt,
                prompt: trimmedPrompt,
                requiresHardware: requiresHardware,
                isCustom: true
            ),
            at: 0
        )
        persistPreferencesIfReady()
    }

    public func deleteCustomSkill(id: UUID) {
        skills.removeAll { $0.id == id && $0.isCustom }
        persistPreferencesIfReady()
    }

    public func resetDemoCanvas() {
        demoCanvas = DemoCanvasState()
    }

    public func runCalibrationTap() async {
        do {
            let receipt: ActionReceipt
            if mode == .hardware, let esp32 = esp32Actuator {
                receipt = try await esp32.runCalibration()
            } else {
                let targetAction = HardwareAction.tap(xNorm: calibration.targetX, yNorm: calibration.targetY, label: "校准靶心")
                let targetActuator: any HardwareActuator = mode == .hardware ? actuator : mockActuator
                receipt = try await targetActuator.execute(targetAction)
            }
            calibration.lastHitOffsetPx = 0.0
            calibration.lastLatencyMs = receipt.latencyMs
            calibration.passed = receipt.accepted
            hardwareStatus.isCalibrated = receipt.accepted
            hardwareStatus.latencyMs = receipt.latencyMs
            statusBanner = "坐标校准通过（\(receipt.latencyMs)ms · 通道 \(receipt.channel)）"
        } catch {
            calibration.passed = false
            hardwareStatus.isCalibrated = false
            statusBanner = error.localizedDescription
        }
    }

    // MARK: - Prompt Planning, Execution & Safety Guard

    public func submitUserPrompt(_ rawText: String) async {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        let priorCompleted = activePlan?.steps.filter { $0.state == .done }.map(\.title) ?? []
        let launch = harness.beginTurn(
            goal: prompt,
            mode: mode,
            wasWorking: isExecuting,
            previousActions: priorCompleted,
            previousMessage: statusBanner ?? ""
        )
        activeTurnGeneration = launch.generation
        activeGoalText = prompt

        messages.append(ChatEntry(role: .user, text: prompt))
        pendingApproval = nil
        pendingApprovalObservation = nil
        activePlanObservation = nil
        activePlanHasExecutedHardwareAction = false
        pausedStepIndex = nil
        lastHardwareExecutedObservation = nil
        awaitingFreshObservation = false
        forceApprovalNextStep = false
        isPlanning = true
        isExecuting = true

        await planAndRun(goal: prompt, generation: launch.generation, forceApprovalForFirstAction: false)
    }

    /// 硬件模式完成单步动作并收到新屏幕画面后，基于最新观测重新规划并继续下一步（绝不沿用旧帧坐标）。
    public func resumeHardwareAfterFreshObservation() async {
        guard mode == .hardware, awaitingFreshObservation else { return }
        guard hasLiveScreenFrame else {
            statusBanner = "尚未收到新的实时屏幕画面，无法继续硬件执行。"
            return
        }
        let currentObs = captureObservationSnapshot()
        if let prevObs = lastHardwareExecutedObservation, prevObs == currentObs {
            statusBanner = "屏幕画面尚未更新，请等待新帧到达后再继续下一步。"
            return
        }
        awaitingFreshObservation = false
        activePlanObservation = nil
        activePlanHasExecutedHardwareAction = false
        isPlanning = true
        isExecuting = true
        let goalToContinue = activeGoalText.isEmpty ? (activePlan?.title ?? "继续当前任务") : activeGoalText
        await planAndRun(goal: goalToContinue, generation: activeTurnGeneration, forceApprovalForFirstAction: false)
    }

    private func planAndRun(goal: String, generation: UInt64, forceApprovalForFirstAction: Bool) async {
        // 锁定规划器实际读取的那一帧快照，回包后必须严格核对帧版本未漂移
        let plannedObservation = captureObservationSnapshot()
        let plannedHadLiveFrame = hasLiveScreenFrame

        let recentHistory = messages.suffix(6).map { "\($0.role.rawValue): \($0.text)" }
        let planInput = MobilePlanInput(
            goal: goal,
            mode: mode,
            screenLines: activeFrameScreenText,
            screenJPEG: latestFrameJPEG,
            recentMessages: recentHistory,
            textInputStrategy: textInputStrategy,
            aiConfig: aiConfig,
            apiKey: secretStore.loadSecret(account: Self.apiKeySecretAccount),
            cloudHost: cloudConfig.mqttHost
        )
        let output = await planner.plan(planInput)
        isPlanning = false
        guard generation == activeTurnGeneration else { return }

        lastPlanSource = output.source
        if let notice = output.fallbackNotice {
            statusBanner = notice
        }
        pendingPlanReply = output.reply.isEmpty ? nil : output.reply
        let plan = TaskPlan(title: output.planTitle, mode: mode, steps: output.steps)

        // 硬件模式时序保护：规划期间换页或停止共享，立刻作废旧帧规划，绝不下发旧坐标
        if mode == .hardware {
            let currentObs = captureObservationSnapshot()
            if plannedHadLiveFrame && (!hasLiveScreenFrame || currentObs != plannedObservation) {
                var stalePlan = plan
                for i in stalePlan.steps.indices {
                    stalePlan.steps[i].state = .cancelled
                }
                stalePlan.isFinished = true
                activePlan = stalePlan
                activePlanObservation = nil
                activePlanHasExecutedHardwareAction = false
                isExecuting = false
                awaitingFreshObservation = hasLiveScreenFrame
                statusBanner = hasLiveScreenFrame
                    ? "规划期间屏幕画面已变化，已作废旧画面规划，请基于最新画面重新规划。"
                    : "规划期间屏幕共享已停止，已作废本次硬件操作。"
                syncLiveActivity()
                return
            }
        }

        activePlanObservation = plannedHadLiveFrame ? plannedObservation : nil
        activePlanHasExecutedHardwareAction = false
        forceApprovalNextStep = forceApprovalForFirstAction
        activePlan = plan
        if mode == .demo {
            demoCanvas.currentScreenTitle = plan.title
            demoCanvas.highlightPaymentButton = false
            demoCanvas.lastActionBadge = "开始演示：\(plan.title)"
        }
        syncLiveActivity()

        await executePlan(from: 0, generation: generation)
    }

    public func resolveApproval(_ decision: ApprovalDecision) async {
        guard let approval = pendingApproval, var plan = activePlan, let idx = pausedStepIndex else {
            return
        }
        let gen = activeTurnGeneration
        let expectedObservation = pendingApprovalObservation
        pendingApproval = nil
        pendingApprovalObservation = nil

        switch decision {
        case .allowOnce:
            // 安全复核：硬件模式在放行前必须确认仍有实时画面且画面/目标未在等待确认期间发生变化
            if mode == .hardware {
                guard hasLiveScreenFrame else {
                    plan.steps[idx].state = .cancelled
                    plan.isFinished = true
                    activePlan = plan
                    isExecuting = false
                    pausedStepIndex = nil
                    statusBanner = "屏幕共享已结束或无实时画面，已拒绝执行旧审批动作。"
                    messages.append(ChatEntry(role: .system, text: "当前无实时屏幕画面，已取消「\(approval.actionSummary)」硬件执行。"))
                    syncLiveActivity()
                    return
                }
                let currentObs = captureObservationSnapshot()
                let labelStillPresent: Bool = {
                    guard let expected = expectedObservation,
                          !expected.ocrTexts.isEmpty,
                          let targetLabel = plan.steps[idx].targetLabel,
                          !targetLabel.isEmpty,
                          expected.ocrTexts.contains(where: { $0.contains(targetLabel) }) else {
                        return true
                    }
                    return currentObs.ocrTexts.contains(where: { $0.contains(targetLabel) })
                }()

                if let expected = expectedObservation,
                   (currentObs != expected || !labelStillPresent) {
                    plan.steps[idx].state = .cancelled
                    plan.isFinished = true
                    activePlan = plan
                    pausedStepIndex = nil
                    statusBanner = "等待确认期间屏幕画面已变化，原坐标已作废，正在基于最新画面重新规划与审批…"
                    messages.append(ChatEntry(role: .system, text: "等待确认期间屏幕内容发生变化，已阻止对旧坐标执行「\(approval.actionSummary)」，正在按最新画面重新规划并等待你确认。"))
                    isPlanning = true
                    isExecuting = true
                    let goalToReplan = activeGoalText.isEmpty ? plan.title : activeGoalText
                    await planAndRun(goal: goalToReplan, generation: gen, forceApprovalForFirstAction: true)
                    return
                }
            }

            plan.steps[idx].state = .running
            activePlan = plan
            if mode == .demo {
                demoCanvas.lastActionBadge = "已放行：\(approval.actionSummary)"
                demoCanvas.actionLog.append("✓ 用户放行「\(approval.actionSummary)」")
            }
            syncLiveActivity()
            let ok = await performStep(at: idx, bypassSafety: true, generation: gen)
            if ok {
                await executePlan(from: idx + 1, generation: gen)
            }
        case .userTakeover:
            plan.steps[idx].state = .done
            plan.steps[idx].detail = "已交由你亲自完成「\(approval.actionSummary)」"
            plan.isFinished = true
            activePlan = plan
            isExecuting = false
            pausedStepIndex = nil
            pendingPlanReply = nil
            if mode == .demo {
                demoCanvas.highlightPaymentButton = false
                demoCanvas.lastActionBadge = "已交由你亲自接手"
                demoCanvas.actionLog.append("✋ 用户亲自接手「\(approval.actionSummary)」")
            }
            _ = harness.finishTurn(
                generation: gen,
                status: .completed,
                outcome: "已交由用户接管完成",
                executedActions: plan.steps.filter { $0.state == .done }.map(\.title)
            )
            messages.append(ChatEntry(role: .assistant, text: "已把控制权交还给你，亲自操作完随时叫我继续。"))
            syncLiveActivity()
        case .denyAndStop:
            await emergencyStopAll(reason: "已拒绝「\(approval.actionSummary)」并立即停止任务。")
        }
    }

    public func emergencyStopAll(reason: String = "已紧急停止当前任务并释放硬件控制。") async {
        await stopCurrentSession(reason: reason, sendToActuator: true, markHardwareStopped: true)
    }

    private func stopCurrentSession(
        reason: String,
        sendToActuator: Bool,
        markHardwareStopped: Bool
    ) async {
        let completedTitles = activePlan?.steps.filter { $0.state == .done }.map(\.title) ?? []
        activeTurnGeneration = harness.interruptCurrent(reason: reason, executedActions: completedTitles)
        if markHardwareStopped && esp32Actuator != nil {
            hardwareEmergencyStopped = true
            latestESP32Status = latestESP32Status?.withEmergencyStopped(true)
        }
        pendingApproval = nil
        pendingApprovalObservation = nil
        activePlanObservation = nil
        activePlanHasExecutedHardwareAction = false
        pausedStepIndex = nil
        lastHardwareExecutedObservation = nil
        awaitingFreshObservation = false
        forceApprovalNextStep = false
        pendingPlanReply = nil
        isPlanning = false
        isExecuting = false
        if mode == .demo {
            demoCanvas.highlightPaymentButton = false
            demoCanvas.lastActionBadge = "已急停"
            demoCanvas.actionLog.append("⛔ \(reason)")
        }
        if var plan = activePlan {
            for i in plan.steps.indices where plan.steps[i].state == .running || plan.steps[i].state == .waitingApproval || plan.steps[i].state == .pending {
                plan.steps[i].state = .cancelled
            }
            plan.isFinished = true
            activePlan = plan
        }
        messages.append(ChatEntry(role: .system, text: reason))
        statusBanner = reason
        syncLiveActivity()
        if sendToActuator {
            await actuator.emergencyStop()
        }
        await mockActuator.emergencyStop()
        await mockActuator.resetEmergencyStop()
    }

    /// 检查 WidgetExtension（灵动岛）写入的审批或急停指令
    public func pollSharedExtensionCommands() async {
        if bridge.consumeStopSignal() {
            await emergencyStopAll(reason: "你在灵动岛点击了停止，任务已立刻中止。")
            return
        }
        if let action = bridge.consumeApprovalDecision(),
           let pending = pendingApproval,
           action.approvalId == pending.id {
            await resolveApproval(action.decision)
        }
    }

    // MARK: - Internal Execution Engine

    private func executePlan(from startIndex: Int, generation: UInt64) async {
        guard let plan = activePlan, generation == activeTurnGeneration else {
            isExecuting = false
            return
        }

        for idx in startIndex..<plan.steps.count {
            guard isExecuting, generation == activeTurnGeneration else { return }
            let continued = await performStep(at: idx, bypassSafety: false, generation: generation)
            if !continued {
                return
            }
        }

        guard generation == activeTurnGeneration else { return }
        if var finished = activePlan {
            finished.isFinished = true
            activePlan = finished
            let modeHint = lastStepCapabilities.allowsInput ? "已执行完毕" : "已为你整理好分步指引"
            _ = harness.finishTurn(
                generation: generation,
                status: .completed,
                outcome: modeHint,
                executedActions: finished.steps.filter { $0.state == .done }.map(\.title)
            )
            let replyText: String
            if let plannedReply = pendingPlanReply, !plannedReply.isEmpty, lastPlanSource != .offlineDemo {
                replyText = plannedReply
            } else if let plannedReply = pendingPlanReply, !plannedReply.isEmpty, !lastStepCapabilities.allowsInput {
                replyText = plannedReply
            } else {
                replyText = "「\(finished.title)」\(modeHint)。需要接着处理下一步吗？"
            }
            pendingPlanReply = nil
            messages.append(ChatEntry(role: .assistant, text: replyText))
        }
        isExecuting = false
        pausedStepIndex = nil
        syncLiveActivity()
    }

    private func performStep(at index: Int, bypassSafety: Bool, generation: UInt64) async -> Bool {
        guard generation == activeTurnGeneration, var plan = activePlan, index < plan.steps.count else { return false }
        plan.steps[index].state = .running
        activePlan = plan
        syncLiveActivity()

        let step = plan.steps[index]
        let effectiveSafetyLevel: SafetyLevel = forceApprovalNextStep ? .everyAction : safetyLevel
        let guardEngine = SafetyGuard(level: effectiveSafetyLevel)

        // 先异步查询硬件就绪状态；之后再在无 await 间隔的同步临界区统一复核帧与权限（杜绝 await 期间停止共享/换页 TOCTOU）
        let planAllowsHardware: Bool = (mode == .demo) || (lastPlanSource == .remoteLLM)
        let rawHardwareReady: Bool
        if mode == .hardware {
            if !planAllowsHardware {
                rawHardwareReady = false
            } else if let esp32 = esp32Actuator {
                rawHardwareReady = await esp32.isReadyForAutomatedInput
            } else if hasCustomHardwareActuator {
                rawHardwareReady = await actuator.isConnected
            } else {
                rawHardwareReady = false
            }
        } else {
            rawHardwareReady = (mode == .demo)
        }

        // 所有 await 返回后立即重新校验会话代次、实时画面、帧版本与单步门禁
        guard generation == activeTurnGeneration, var freshPlan = activePlan, index < freshPlan.steps.count else {
            return false
        }

        // 硬件模式单步观测边界：每一份由单帧规划出的计划最多只允许下发 1 次物理动作；
        // 即使第 1 步等回执期间已经到了新画面，第 2 步也属于旧规划坐标，必须停止并基于新画面重新规划。
        if mode == .hardware, step.action != nil, activePlanHasExecutedHardwareAction {
            freshPlan.steps[index].state = .pending
            freshPlan.steps[index].detail = "等待基于最新屏幕画面重新规划后再执行：\(step.detail)"
            activePlan = freshPlan
            pausedStepIndex = index
            awaitingFreshObservation = true
            isExecuting = false
            statusBanner = "已完成本轮单步硬件操作，请基于最新屏幕画面重新规划后再继续下一步"
            syncLiveActivity()
            return false
        }

        let hasFrameForStep: Bool = (mode == .demo) ? true : hasLiveScreenFrame
        let dispatchBlockReason: String? = (mode == .hardware && step.action != nil)
            ? validateHardwareDispatch(generation: generation, expectedObservation: activePlanObservation)
            : nil

        let hwReady = rawHardwareReady && (dispatchBlockReason == nil)
        let capabilities = harness.resolveCapabilities(mode: mode, hasFrame: hasFrameForStep, hardwareInputReady: hwReady)
        lastStepCapabilities = capabilities

        // 若硬件模式下画面已漂移（例如在等待就绪/审批期间换页），直接中止旧坐标动作并提示重规划
        if mode == .hardware, step.action != nil, let blockReason = dispatchBlockReason, hasFrameForStep {
            freshPlan.steps[index].state = .cancelled
            freshPlan.isFinished = true
            activePlan = freshPlan
            isExecuting = false
            awaitingFreshObservation = true
            statusBanner = blockReason
            syncLiveActivity()
            return false
        }

        // 仅在真正具备输入能力（或 Demo 模式）时才触发高危审批拦截；无画面/降级指引不会进入硬件审批
        if let action = step.action, capabilities.allowsInput, !bypassSafety,
           let approval = guardEngine.evaluate(
            action: action,
            targetLabel: step.targetLabel,
            screenContext: "\(step.title) \(step.detail)",
            appName: step.targetApp
           ) {
            forceApprovalNextStep = false
            freshPlan.steps[index].state = .waitingApproval
            activePlan = freshPlan
            pendingApproval = approval
            pendingApprovalObservation = activePlanObservation ?? captureObservationSnapshot()
            pausedStepIndex = index
            statusBanner = "高危操作已暂停：\(approval.category.title)"
            if mode == .demo {
                if case let .tap(x, y, _) = action {
                    demoCanvas.lastTapPoint = ScreenNormPoint(x: x, y: y)
                    demoCanvas.rippleSequence += 1
                }
                demoCanvas.currentScreenTitle = "\(step.targetApp) · 高危拦截中"
                demoCanvas.highlightPaymentButton = (approval.category == .payment)
                demoCanvas.lastActionBadge = "待确认：\(approval.actionSummary)"
                demoCanvas.actionLog.append("🛡 拦截「\(approval.actionSummary)」等待确认")
            }
            syncLiveActivity()
            // 同步将高危审批卡片推送至 StopWatch 表盘（可按黄色 A 键物理放行或 B 键急停）
            if mode == .hardware, let esp32 = esp32Actuator {
                try? await esp32.sendApprovalPrompt(approval)
            }
            return false
        }

        if capabilities.allowsInput, let action = step.action {
            // 下发前最后一道同步门禁：无任何 await 间隔，保证不会向物理硬件发送过期/无帧动作
            if mode == .hardware, let finalReason = validateHardwareDispatch(generation: generation, expectedObservation: activePlanObservation) {
                freshPlan.steps[index].state = .cancelled
                freshPlan.isFinished = true
                activePlan = freshPlan
                isExecuting = false
                statusBanner = finalReason
                syncLiveActivity()
                return false
            }

            forceApprovalNextStep = false
            let obsBeforeExecute = activePlanObservation ?? captureObservationSnapshot()
            if mode == .hardware {
                activePlanHasExecutedHardwareAction = true
                lastHardwareExecutedObservation = obsBeforeExecute
            }
            let runner: any HardwareActuator = mode == .hardware ? actuator : mockActuator
            do {
                let receipt = try await runner.execute(action)
                guard generation == activeTurnGeneration, var postPlan = activePlan, index < postPlan.steps.count else {
                    return false
                }
                postPlan.steps[index].latencyMs = receipt.latencyMs
                postPlan.steps[index].detail = "\(step.detail) · \(receipt.channel) \(receipt.latencyMs)ms"
                if mode == .demo {
                    recordDemoCanvasAction(action, step: step, latencyMs: receipt.latencyMs)
                }

                // 写入共享 LiveHarness 进度板与无控件树看门狗
                if let harnessAction = Self.toAgentAction(action) {
                    let frameHash: UInt64
                    if latestFrameHash != 0 {
                        frameHash = latestFrameHash
                    } else {
                        syntheticStepHashCounter &+= 1
                        frameHash = syntheticStepHashCounter
                    }
                    let verdict = harness.recordExecutedStep(
                        generation: generation,
                        action: harnessAction,
                        screenHash: frameHash,
                        appName: step.targetApp,
                        succeeded: receipt.accepted
                    )
                    switch verdict {
                    case .healthy:
                        break
                    case let .switchStrategy(_, reason, _):
                        statusBanner = "看门狗提醒：\(reason)"
                    case let .suspendForHuman(reason, _):
                        postPlan.steps[index].state = .done
                        postPlan.isFinished = true
                        activePlan = postPlan
                        isExecuting = false
                        statusBanner = "已自动暂停等待你接手：\(reason)"
                        messages.append(ChatEntry(role: .system, text: "界面似乎没有按预期推进（\(reason)），已为你停下，请确认后继续。"))
                        syncLiveActivity()
                        return false
                    }
                }
                postPlan.steps[index].state = .done
                activePlan = postPlan
                syncLiveActivity()
                return true
            } catch {
                guard generation == activeTurnGeneration else { return false }
                let isHardwareStopped = (error as? HardwareActuatorError) == .emergencyStopped
                await stopCurrentSession(
                    reason: "执行中断：\(error.localizedDescription)",
                    sendToActuator: !isHardwareStopped,
                    markHardwareStopped: true
                )
                return false
            }
        } else {
            // 副驾模式、无实时画面、离线演示回退或硬件未就绪时自动降级为只读指引，绝不越权发送输入
            let prefix: String
            if mode == .hardware && !hasFrameForStep {
                prefix = "未收到实时屏幕画面，已禁止盲操作："
                statusBanner = "当前未收到实时屏幕画面，已阻止硬件点击，请先开启屏幕共享。"
            } else if mode == .hardware && !planAllowsHardware {
                prefix = "离线模式已降级指引："
            } else if mode == .hardware && !hwReady {
                prefix = "硬件未就绪，已降级指引："
            } else {
                prefix = "副驾指引："
            }
            freshPlan.steps[index].detail = "\(prefix)\(step.detail)"
            freshPlan.steps[index].state = .done
            activePlan = freshPlan
            syncLiveActivity()
            return true
        }
    }

    private func recordDemoCanvasAction(_ action: HardwareAction, step: PlanStep, latencyMs: Int) {
        demoCanvas.currentScreenTitle = "\(step.targetApp)（Demo 虚拟屏）"
        demoCanvas.highlightPaymentButton = false
        switch action {
        case let .tap(x, y, label):
            demoCanvas.lastTapPoint = ScreenNormPoint(x: x, y: y)
            demoCanvas.rippleSequence += 1
            demoCanvas.lastActionBadge = "点击「\(label ?? step.title)」(\(latencyMs)ms)"
        case let .longPress(x, y, durationMs, label):
            demoCanvas.lastTapPoint = ScreenNormPoint(x: x, y: y)
            demoCanvas.rippleSequence += 1
            demoCanvas.lastActionBadge = "长按「\(label ?? step.title)」\(durationMs)ms"
        case let .swipe(_, _, tx, ty, _):
            demoCanvas.lastTapPoint = ScreenNormPoint(x: tx, y: ty)
            demoCanvas.rippleSequence += 1
            demoCanvas.lastActionBadge = "滑动屏幕 (\(latencyMs)ms)"
        case let .typeText(text, _):
            demoCanvas.typedBuffer = text
            demoCanvas.lastActionBadge = "输入 \(text.count) 字 (\(latencyMs)ms)"
        case let .hotkey(keys):
            demoCanvas.lastActionBadge = "快捷键 \(keys.joined(separator: "+")) (\(latencyMs)ms)"
        case .home:
            demoCanvas.currentScreenTitle = "iPhone 主屏幕（Demo 虚拟屏）"
            demoCanvas.lastActionBadge = "返回主屏幕"
        case .emergencyStop:
            demoCanvas.lastActionBadge = "急停"
        }
        demoCanvas.actionLog.append("• \(demoCanvas.lastActionBadge)")
        if demoCanvas.actionLog.count > 8 {
            demoCanvas.actionLog.removeFirst(demoCanvas.actionLog.count - 8)
        }
    }

    private static func toAgentAction(_ action: HardwareAction) -> AgentAction? {
        switch action {
        case let .tap(x, y, label):
            return .click(elementId: nil, x: Int((x * 1000).rounded()), y: Int((y * 1000).rounded()), label: label ?? "")
        case let .longPress(x, y, _, label):
            return .click(elementId: nil, x: Int((x * 1000).rounded()), y: Int((y * 1000).rounded()), label: label ?? "长按")
        case let .swipe(fx, fy, tx, ty, _):
            return .drag(
                fromX: Int((fx * 1000).rounded()),
                fromY: Int((fy * 1000).rounded()),
                toX: Int((tx * 1000).rounded()),
                toY: Int((ty * 1000).rounded()),
                label: "滑动"
            )
        case let .typeText(text, _):
            return .type(text: text, elementId: nil, x: nil, y: nil, submit: false)
        case let .hotkey(keys):
            guard let last = keys.last else { return nil }
            return .hotkey(key: last, modifiers: Array(keys.dropLast()))
        case .home:
            return .hotkey(key: "home", modifiers: [])
        case .emergencyStop:
            return nil
        }
    }

    private func syncHardwareStatusForMode() {
        switch mode {
        case .copilot:
            hardwareStatus.isConnected = false
            hardwareStatus.channel = "纯软件副驾"
            hardwareStatus.latencyMs = nil
        case .hardware:
            hardwareStatus.deviceName = "OhMyDive Click (ESP32-S3)"
            if esp32Actuator != nil {
                hardwareStatus.isConnected = hardwareHIDReady && !hardwareEmergencyStopped
                hardwareStatus.channel = hardwareStatus.isConnected ? "BLE HID 0x0D + GATT" : blePhase.displayText
            } else if hasCustomHardwareActuator {
                hardwareStatus.isConnected = true
                hardwareStatus.channel = actuator.channelName
            } else {
                hardwareStatus.isConnected = false
                hardwareStatus.channel = "未连接（点击扫描 StopWatch）"
                hardwareStatus.latencyMs = nil
            }
        case .demo:
            hardwareStatus.isConnected = true
            hardwareStatus.deviceName = "虚拟硬件仿真器 (Demo)"
            hardwareStatus.channel = "本地仿真 (MockActuator)"
            hardwareStatus.batteryPercent = 100
            hardwareStatus.isUSBPowered = true
            hardwareStatus.latencyMs = 22
        }
    }

    private func syncLiveActivity() {
        guard let plan = activePlan else { return }
        let currentStep = plan.steps.first(where: { $0.state == .waitingApproval || $0.state == .running })
            ?? plan.steps.last
        let snapshot = SharedLiveActivitySnapshot(
            taskTitle: plan.title,
            stepSummary: currentStep?.title ?? "准备就绪",
            completedSteps: plan.completedCount,
            totalSteps: plan.steps.count,
            isRunning: isExecuting,
            pendingApproval: pendingApproval
        )
        try? bridge.saveLiveActivity(snapshot)
        onLiveActivitySync?(snapshot)
    }
}
