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
    public var mode: OperatingMode = .copilot {
        didSet { syncHardwareStatusForMode() }
    }
    public var cloudConfig = CloudConfig()
    public var safetyLevel: SafetyLevel = .highRiskOnly
    public var textInputStrategy: TextInputStrategy = .hidUnicode

    // 隐私同意状态（App Store Guideline 5.1.2：未同意前禁止拉起系统屏幕共享）
    public var hasAcceptedScreenPrivacyConsent: Bool = false
    public var showPrivacyConsentSheet: Bool = false
    public var showSettingsSheet: Bool = false

    /// 供 iOS 27+ 主 App 注入 ScreenCaptureKit（SCContentSharingPicker / SCStream）启停回调；
    /// 未注入时（例如单元测试或 macOS 预览）直接更新本地状态，方便无真机联调。
    public var onRequestNativeScreenShareStart: (() -> Void)?
    public var onRequestNativeScreenShareStop: (() -> Void)?
    /// 供 iOS 主 App 注入 CoreBluetooth 扫描/回连 ESP32 StopWatch 回调。
    public var onRequestBLEScan: (() -> Void)?

    // 实时状态
    public var screenMetrics = ScreenShareMetrics()
    public var hardwareStatus = HardwareStatus()
    public var calibration = CalibrationStatus()
    public var isVoiceListening: Bool = false
    public var isExecuting: Bool = false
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
    private var pausedStepIndex: Int?
    private var activeTurnGeneration: UInt64 = 0

    public init(
        actuator: (any HardwareActuator)? = nil,
        bridge: AppGroupBridge = AppGroupBridge()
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
        syncHardwareStatusForMode()
    }

    public func attachHardwareActuator(_ newActuator: any HardwareActuator, deviceName: String = "OhMyDive Click (ESP32-S3)") {
        self.actuator = newActuator
        self.hasCustomHardwareActuator = true
        self.esp32Actuator = newActuator as? ESP32TransportActuator
        self.mode = .hardware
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

    public func requestBLEScan() {
        if let onRequestBLEScan {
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
            hardwareEncrypted = st.bleEncrypted
            hardwareHIDReady = st.hidReady
            hardwareEmergencyStopped = st.emergencyStopped
            hardwareStatus.isConnected = st.bleConnected && st.hidReady
            hardwareStatus.batteryPercent = st.battery
            hardwareStatus.channel = st.isReadyForHIDInput ? "BLE HID 0x0D + GATT" : (st.bleConnected ? "已连蓝牙 · 待配对 HID" : "未连接")
            if st.isReadyForHIDInput && mode == .copilot {
                mode = .hardware
            }
            if st.emergencyStopped {
                statusBanner = "StopWatch 当前处于物理急停锁定状态，请按蓝色 B 键或点击解除急停"
            }

        case let .physicalEmergencyStop(source):
            hardwareEmergencyStopped = true
            let reason = source == "hardware_button"
                ? "已在 StopWatch 按下蓝色 B 键物理急停，所有硬件输出已锁死。"
                : "收到 ESP32 急停事件，任务已中止。"
            await emergencyStopAll(reason: reason)

        case .physicalResumed:
            hardwareEmergencyStopped = false
            statusBanner = "StopWatch 已解除急停，恢复待命"

        case let .physicalApprovalDecision(id, decision):
            if let pending = pendingApproval, pending.id.uuidString == id {
                await resolveApproval(decision)
            }

        case let .disconnected(cancelledCount):
            hardwareEncrypted = false
            hardwareHIDReady = false
            hardwareStatus.isConnected = false
            hardwareStatus.isCalibrated = false
            hardwareStatus.latencyMs = nil
            hardwareStatus.channel = "蓝牙已断开"
            calibration.passed = false
            if isExecuting || cancelledCount > 0 {
                await emergencyStopAll(reason: "与 ESP32 StopWatch 蓝牙连接断开，已中止当前任务（绝不自动重放未确认动作）。")
            } else {
                statusBanner = "与 ESP32 StopWatch 蓝牙连接已断开，重连后需重新确认校准"
            }

        case let .calibrationChanged(passed, _, reason):
            calibration.passed = passed
            hardwareStatus.isCalibrated = passed
            statusBanner = reason
        }
    }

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

    public func acceptPrivacyConsentAndStartShare() {
        hasAcceptedScreenPrivacyConsent = true
        showPrivacyConsentSheet = false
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
        screenMetrics = ScreenShareMetrics(
            isBroadcasting: true,
            memoryMB: 0,
            framesSent: max(1, screenMetrics.framesSent),
            framesSkippedStatic: screenMetrics.framesSkippedStatic,
            lastFrameAt: Date(),
            width: 540,
            height: 1170
        )
        statusBanner = "已开启 ScreenCaptureKit 进程内看屏"
    }

    public func recordCapturedFrame(sent: Bool, width: Int, height: Int) {
        screenMetrics.isBroadcasting = true
        screenMetrics.width = width
        screenMetrics.height = height
        if sent {
            screenMetrics.framesSent += 1
            screenMetrics.lastFrameAt = Date()
        } else {
            screenMetrics.framesSkippedStatic += 1
        }
    }

    public func stopScreenShareSession() {
        screenMetrics.isBroadcasting = false
        screenMetrics.memoryMB = 0
        statusBanner = "已停止屏幕共享"
    }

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

        messages.append(ChatEntry(role: .user, text: prompt))
        let plan = buildPlan(for: prompt)
        activePlan = plan
        pendingApproval = nil
        pausedStepIndex = nil
        isExecuting = true
        syncLiveActivity()

        await executePlan(from: 0, generation: launch.generation)
    }

    public func resolveApproval(_ decision: ApprovalDecision) async {
        guard let approval = pendingApproval, var plan = activePlan, let idx = pausedStepIndex else {
            return
        }
        let gen = activeTurnGeneration
        pendingApproval = nil

        switch decision {
        case .allowOnce:
            plan.steps[idx].state = .running
            activePlan = plan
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
        let completedTitles = activePlan?.steps.filter { $0.state == .done }.map(\.title) ?? []
        activeTurnGeneration = harness.interruptCurrent(reason: reason, executedActions: completedTitles)
        await actuator.emergencyStop()
        await mockActuator.emergencyStop()
        if esp32Actuator != nil {
            hardwareEmergencyStopped = true
        }
        pendingApproval = nil
        pausedStepIndex = nil
        isExecuting = false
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
            messages.append(ChatEntry(role: .assistant, text: "「\(finished.title)」\(modeHint)。需要接着处理下一步吗？"))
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
        let guardEngine = SafetyGuard(level: safetyLevel)

        if let action = step.action, !bypassSafety,
           let approval = guardEngine.evaluate(
            action: action,
            targetLabel: step.targetLabel,
            screenContext: "\(step.title) \(step.detail)",
            appName: step.targetApp
           ) {
            plan.steps[index].state = .waitingApproval
            activePlan = plan
            pendingApproval = approval
            pausedStepIndex = index
            statusBanner = "高危操作已暂停：\(approval.category.title)"
            syncLiveActivity()
            // 同步将高危审批卡片推送至 StopWatch 表盘（可按黄色 A 键物理放行或 B 键急停）
            if mode == .hardware, let esp32 = esp32Actuator {
                try? await esp32.sendApprovalPrompt(approval)
            }
            return false
        }

        let hwReady: Bool
        if mode == .hardware {
            if let esp32 = esp32Actuator {
                hwReady = await esp32.isReadyForAutomatedInput
            } else if hasCustomHardwareActuator {
                hwReady = await actuator.isConnected
            } else {
                hwReady = false
            }
        } else {
            hwReady = (mode == .demo)
        }
        let capabilities = harness.resolveCapabilities(mode: mode, hasFrame: true, hardwareInputReady: hwReady)
        lastStepCapabilities = capabilities

        if capabilities.allowsInput, let action = step.action {
            let runner: any HardwareActuator = mode == .hardware ? actuator : mockActuator
            do {
                let receipt = try await runner.execute(action)
                guard generation == activeTurnGeneration else { return false }
                plan.steps[index].latencyMs = receipt.latencyMs
                plan.steps[index].detail = "\(step.detail) · \(receipt.channel) \(receipt.latencyMs)ms"
            } catch {
                await emergencyStopAll(reason: "执行中断：\(error.localizedDescription)")
                return false
            }
        } else {
            // 副驾模式或硬件未就绪/未校准时自动降级为只读指引，绝不越权发送输入
            let prefix = (mode == .hardware && !hwReady) ? "硬件未就绪，已降级指引：" : "副驾指引："
            plan.steps[index].detail = "\(prefix)\(step.detail)"
        }

        plan.steps[index].state = .done
        activePlan = plan
        syncLiveActivity()
        return true
    }

    private func buildPlan(for prompt: String) -> TaskPlan {
        let lower = prompt.lowercased()
        if lower.contains("买") || lower.contains("点一杯") || lower.contains("下单") || lower.contains("支付") || lower.contains("美式") {
            return TaskPlan(
                title: "外卖点单（付款前自动停）",
                mode: mode,
                steps: [
                    PlanStep(
                        title: "唤起 Spotlight 打开外卖 App",
                        detail: "发送 Cmd+Space 搜索并打开目标点单 App",
                        action: .hotkey(keys: ["cmd", "space"]),
                        targetApp: "美团外卖"
                    ),
                    PlanStep(
                        title: "选择商品并加入购物车",
                        detail: "视觉定位「少冰美式」并点击加入购物车",
                        action: .tap(xNorm: 0.78, yNorm: 0.64, label: "选规格/加购"),
                        targetApp: "美团外卖",
                        targetLabel: "选规格/加购"
                    ),
                    PlanStep(
                        title: "停在付款按钮前等待确认",
                        detail: "准备点击「确认支付 ¥38.00」",
                        action: .tap(xNorm: 0.80, yNorm: 0.92, label: "确认支付 ¥38.00"),
                        targetApp: "美团外卖",
                        targetLabel: "确认支付 ¥38.00"
                    )
                ]
            )
        }

        if lower.contains("备忘录") || lower.contains("清单") || lower.contains("note") {
            return TaskPlan(
                title: "新建备忘录并写入内容",
                mode: mode,
                steps: [
                    PlanStep(
                        title: "打开系统备忘录",
                        detail: "通过 Cmd+Space 搜索“备忘录”并回车打开",
                        action: .hotkey(keys: ["cmd", "space"]),
                        targetApp: "备忘录"
                    ),
                    PlanStep(
                        title: "点击右下角新建按钮",
                        detail: "定位右下角新建图标 (0.89, 0.91)",
                        action: .tap(xNorm: 0.89, yNorm: 0.91, label: "新建备忘录"),
                        targetApp: "备忘录",
                        targetLabel: "新建备忘录"
                    ),
                    PlanStep(
                        title: "输入中文清单内容",
                        detail: "写入「购物清单：牛奶、鸡蛋、咖啡」",
                        action: .typeText(text: "购物清单\n牛奶\n鸡蛋\n咖啡", strategy: textInputStrategy),
                        targetApp: "备忘录",
                        targetLabel: "正文输入框"
                    )
                ]
            )
        }

        return TaskPlan(
            title: "当前屏幕分析与辅助处理",
            mode: mode,
            steps: [
                PlanStep(
                    title: "采集当前清晰屏幕帧",
                    detail: "通过 ReplayKit 帧差引擎获取当前画面",
                    action: nil,
                    targetApp: "当前屏幕"
                ),
                PlanStep(
                    title: "云端视觉识别与要点提取",
                    detail: "发送至 \(cloudConfig.mqttHost) 提炼关键信息与下一步建议",
                    action: nil,
                    targetApp: "当前屏幕"
                )
            ]
        )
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
                hardwareStatus.channel = hardwareStatus.isConnected ? "BLE HID 0x0D + GATT" : "等待蓝牙连接与 HID 握手"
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
    }
}
