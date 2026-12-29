import Foundation

/// 底层字节流传输抽象（iOS 真机由 CoreBluetooth GATT 实现；单测可注入仿真通道验证全生命周期）。
public protocol ESP32ByteTransport: Sendable {
    var channelName: String { get }
    var isLinkConnected: Bool { get async }
    var maxWriteChunkBytes: Int { get async }
    func writeChunk(_ data: Data) async throws
}

/// ESP32 硬件生命周期事件（向 UI / LiveHarness 会话层上抛实时状态）。
public enum ESP32ActuatorLifecycleEvent: Equatable, Sendable {
    case statusUpdated(ESP32DeviceStatus)
    case physicalEmergencyStop(source: String)
    case physicalResumed(source: String)
    case physicalApprovalDecision(id: String, decision: ApprovalDecision)
    case disconnected(cancelledInFlightCount: Int)
    case calibrationChanged(passed: Bool, orientation: ScreenOrientation, reason: String)
}

/// 面向真实 M5Stack StopWatch (ESP32-S3) 的全生命周期执行器：
/// 1. 配对与就绪门禁：必须收到固件 `status` 确认 `ble_connected && ble_encrypted && hid_ready`；
/// 2. 校准与旋转保护：默认需先通过当前方向靶心校准；断连或横竖屏旋转立即失效；
/// 3. 关联回执与超时：每条动作带唯一 `id`，等待匹配 `receipt`（拒绝 `accepted:false` 或超时）；
/// 4. 实体 B 键急停 / A 键放行：急停瞬间失败所有在途等待并锁死通道，A 键直接回传高危审批；
/// 5. 断连零重放恢复：断连立刻清空分帧缓存、中止在途指令且永不自动重发，重连后须重新握手。
public actor ESP32TransportActuator: HardwareActuator {
    public nonisolated let channelName: String
    private let transport: any ESP32ByteTransport
    private let receiptTimeoutMs: Int
    private let requiresCalibration: Bool

    private var assembler = ESP32LineAssembler()
    private var latestStatus: ESP32DeviceStatus?
    private var linkAlive: Bool = false
    private var stopped: Bool = false
    private var calibrated: Bool = false
    private var orientation: ScreenOrientation = .portrait
    private var calibratedOrientation: ScreenOrientation?
    private var commandCounter: UInt64 = 0

    private struct PendingCommand {
        let action: HardwareAction
        let sentAt: Date
        let continuation: CheckedContinuation<ActionReceipt, any Error>
        let timeoutTask: Task<Void, Never>
    }

    private struct PendingStatusWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<ESP32DeviceStatus, any Error>
        let timeoutTask: Task<Void, Never>
    }

    private var pendingReceipts: [String: PendingCommand] = [:]
    private var pendingStatusWaiters: [UInt64: PendingStatusWaiter] = [:]
    private var lifecycleHandler: (@Sendable (ESP32ActuatorLifecycleEvent) -> Void)?

    public init(
        transport: any ESP32ByteTransport,
        receiptTimeoutMs: Int = 3_500,
        requiresCalibration: Bool = true
    ) {
        self.transport = transport
        self.channelName = transport.channelName
        self.receiptTimeoutMs = max(50, receiptTimeoutMs)
        self.requiresCalibration = requiresCalibration
    }

    public func setLifecycleHandler(_ handler: (@Sendable (ESP32ActuatorLifecycleEvent) -> Void)?) {
        self.lifecycleHandler = handler
    }

    public var currentStatus: ESP32DeviceStatus? {
        latestStatus
    }

    public var isEmergencyStopped: Bool {
        stopped || (latestStatus?.emergencyStopped == true)
    }

    public var isCalibratedForCurrentOrientation: Bool {
        calibrated && calibratedOrientation == orientation
    }

    public var currentOrientation: ScreenOrientation {
        orientation
    }

    public var isConnected: Bool {
        get async {
            guard linkAlive else { return false }
            let transportOnline = await transport.isLinkConnected
            guard transportOnline, let st = latestStatus else { return false }
            return st.isReadyForHIDInput && !stopped
        }
    }

    /// 供外层 `LiveHarness` 判断是否满足自动硬件执行前置条件（配对加密 + HID 就绪 + 校准有效 + 未急停）。
    public var isReadyForAutomatedInput: Bool {
        get async {
            guard await isConnected else { return false }
            if requiresCalibration && !isCalibratedForCurrentOrientation {
                return false
            }
            return true
        }
    }

    /// BLE Notify 通道订阅完成后调用：标记链路连通并拉取一次实时 `status`。
    public func handleConnectedAndSubscribed() async throws -> ESP32DeviceStatus {
        assembler.reset()
        linkAlive = true
        return try await requestStatus()
    }

    /// 真机 App 重开/重连握手：先标记链路活跃，并在首次 `status` 因 CCCD 订阅竞态丢包或超时时自动重试，
    /// 避免界面卡死在「正在握手」；若期间已收到表盘主动推送的 `status`，则立即返回就绪状态。
    public func performHandshakeWithRetry(
        maxAttempts: Int = 4,
        initialDelayMs: Int = 120,
        retryDelayMs: Int = 400
    ) async throws -> ESP32DeviceStatus {
        assembler.reset()
        linkAlive = true
        let attempts = max(1, maxAttempts)
        var lastError: any Error = HardwareActuatorError.receiptTimeout(commandId: "status")

        if initialDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(initialDelayMs))
        }
        if let existing = latestStatus, await isLinkOnline() {
            return existing
        }

        for attempt in 0..<attempts {
            try Task.checkCancellation()
            guard await isLinkOnline() else {
                throw HardwareActuatorError.disconnected
            }
            if let existing = latestStatus {
                return existing
            }
            do {
                return try await requestStatus()
            } catch {
                lastError = error
                if let existing = latestStatus, await isLinkOnline() {
                    return existing
                }
                if case HardwareActuatorError.disconnected = error {
                    throw error
                }
                if attempt + 1 < attempts, retryDelayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(retryDelayMs * (attempt + 1)))
                }
            }
        }
        throw lastError
    }

    /// 仅标记链路已连上（尚未发送 status 握手时使用）。
    public func markLinkConnected() {
        assembler.reset()
        linkAlive = true
    }

    /// 屏幕旋转时立即失效旧校准，防止横竖屏错位误点。
    public func setOrientation(_ newOrientation: ScreenOrientation) {
        guard newOrientation != orientation else { return }
        orientation = newOrientation
        if calibrated {
            calibrated = false
            calibratedOrientation = nil
            lifecycleHandler?(.calibrationChanged(passed: false, orientation: newOrientation, reason: "屏幕方向变化，需重新校准"))
        }
    }

    /// 主动向 ESP32 发送 `{"t":"status"}` 并等待状态回报（先注册等待器再写帧，避免快回包竞态丢失）。
    public func requestStatus() async throws -> ESP32DeviceStatus {
        guard await isLinkOnline() else {
            throw HardwareActuatorError.disconnected
        }
        let payload = try ESP32WireProtocol.encodeStatusRequest()
        commandCounter &+= 1
        let waiterID = commandCounter

        return try await withCheckedThrowingContinuation { cont in
            let timeout = receiptTimeoutMs
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(timeout))
                await self?.expireStatusWaiter(id: waiterID)
            }
            pendingStatusWaiters[waiterID] = PendingStatusWaiter(
                id: waiterID,
                continuation: cont,
                timeoutTask: timeoutTask
            )
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.writeFrame(payload)
                } catch {
                    await self.failStatusWaiter(id: waiterID, error: error)
                }
            }
        }
    }

    /// 执行中心靶心校准（无需预先 `isCalibrated`），收到 `accepted: true` 回执后解锁自动执行。
    public func runCalibration() async throws -> ActionReceipt {
        try await requireTransportAndHIDReady()
        let id = nextCommandID(prefix: "cal")
        let payload = try ESP32WireProtocol.encodeCalibrateRequest(id: id)
        let calAction = HardwareAction.tap(xNorm: 0.5, yNorm: 0.5, label: "校准靶心")
        let receipt = try await dispatchAndAwaitReceipt(id: id, action: calAction, frame: payload)
        if receipt.accepted {
            calibrated = true
            calibratedOrientation = orientation
            lifecycleHandler?(.calibrationChanged(passed: true, orientation: orientation, reason: "靶心校准通过"))
        }
        return receipt
    }

    /// 将高危审批卡片同步推送至 StopWatch 圆形 AMOLED 表盘，用户可直接按黄色 A 键放行或按蓝色 B 键急停。
    public func sendApprovalPrompt(_ request: ApprovalRequest) async throws {
        guard await isLinkOnline() else {
            throw HardwareActuatorError.disconnected
        }
        let frame = try ESP32WireProtocol.encodeApprovalPrompt(
            id: request.id.uuidString,
            appName: request.appName,
            label: request.actionSummary
        )
        try await writeFrame(frame)
    }

    /// 从 App 主动下发解除急停指令（仅在用户明确点击恢复时调用）。
    public func resumeFromEmergencyStop() async throws {
        guard await isLinkOnline() else {
            throw HardwareActuatorError.disconnected
        }
        let frame = try ESP32WireProtocol.encodeResumeRequest()
        try await writeFrame(frame)
        stopped = false
        if let st = latestStatus {
            latestStatus = st.withEmergencyStopped(false)
        }
    }

    public func execute(_ action: HardwareAction) async throws -> ActionReceipt {
        if case .emergencyStop = action {
            await emergencyStop()
            return ActionReceipt(
                action: .emergencyStop,
                channel: channelName,
                latencyMs: 1,
                accepted: true,
                note: "已向 ESP32 下发紧急停止并锁定通道"
            )
        }

        try await requireTransportAndHIDReady()
        if requiresCalibration && !isCalibratedForCurrentOrientation {
            throw HardwareActuatorError.notCalibrated
        }

        let id = nextCommandID(prefix: "act")
        let frame = try ESP32WireProtocol.encodeActionFrame(action, id: id, orientation: orientation)
        return try await dispatchAndAwaitReceipt(id: id, action: action, frame: frame)
    }

    public func emergencyStop() async {
        stopped = true
        failAllPending(with: HardwareActuatorError.emergencyStopped)
        if let frame = try? ESP32WireProtocol.encodeEmergencyStopRequest(),
           await isLinkOnline() {
            try? await writeFrame(frame)
        }
    }

    /// BLE 链路断开时调用：立刻中止所有在途等待并失效校准，绝不静默重放未确认动作。
    public func handleDisconnect() {
        linkAlive = false
        latestStatus = nil
        calibrated = false
        calibratedOrientation = nil
        assembler.reset()
        let cancelled = pendingReceipts.count
        failAllPending(with: HardwareActuatorError.disconnected)
        lifecycleHandler?(.disconnected(cancelledInFlightCount: cancelled))
    }

    /// 供 CoreBluetooth `didUpdateValueFor` 或仿真通道喂入原始 Notify 字节流。
    public func handleIncomingBytes(_ data: Data) {
        let lines = assembler.push(data)
        for line in lines {
            guard let event = ESP32WireProtocol.decodeEventLine(line) else { continue }
            processEvent(event)
        }
    }

    // MARK: - Internal Helpers

    private func isLinkOnline() async -> Bool {
        guard linkAlive else { return false }
        return await transport.isLinkConnected
    }

    private func requireTransportAndHIDReady() async throws {
        guard await isLinkOnline() else {
            throw HardwareActuatorError.disconnected
        }
        guard !isEmergencyStopped else {
            throw HardwareActuatorError.emergencyStopped
        }
        guard let st = latestStatus, st.bleConnected && st.bleEncrypted && st.hidReady else {
            throw HardwareActuatorError.hidNotReady
        }
    }

    private func nextCommandID(prefix: String) -> String {
        commandCounter &+= 1
        return "\(prefix)-\(commandCounter)"
    }

    private func writeFrame(_ frame: Data) async throws {
        let maxChunk = await transport.maxWriteChunkBytes
        let chunks = ESP32WireProtocol.chunkForWrite(frame, maxChunkBytes: maxChunk)
        do {
            for chunk in chunks {
                try await transport.writeChunk(chunk)
            }
        } catch {
            throw HardwareActuatorError.transportFailure(error.localizedDescription)
        }
    }

    private func dispatchAndAwaitReceipt(id: String, action: HardwareAction, frame: Data) async throws -> ActionReceipt {
        let sentAt = Date()
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = receiptTimeoutMs
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(timeout))
                await self?.expireReceipt(id: id)
            }
            pendingReceipts[id] = PendingCommand(
                action: action,
                sentAt: sentAt,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.writeFrame(frame)
                } catch {
                    await self.failReceipt(id: id, error: error)
                }
            }
        }
    }

    private func processEvent(_ event: ESP32IncomingEvent) {
        switch event {
        case let .status(status):
            latestStatus = status
            stopped = status.emergencyStopped
            let waiters = pendingStatusWaiters.values
            pendingStatusWaiters.removeAll()
            for w in waiters {
                w.timeoutTask.cancel()
                w.continuation.resume(returning: status)
            }
            if status.emergencyStopped {
                failAllPending(with: HardwareActuatorError.emergencyStopped)
            }
            lifecycleHandler?(.statusUpdated(status))

        case let .receipt(id, accepted, latencyMs, note):
            guard let pending = pendingReceipts.removeValue(forKey: id) else { return }
            pending.timeoutTask.cancel()
            if accepted {
                let measuredMs = latencyMs > 0 ? latencyMs : max(1, Int(Date().timeIntervalSince(pending.sentAt) * 1000))
                let receipt = ActionReceipt(
                    action: pending.action,
                    channel: channelName,
                    latencyMs: measuredMs,
                    accepted: true,
                    note: note.isEmpty ? nil : note
                )
                pending.continuation.resume(returning: receipt)
            } else if note == "emergency_stopped" {
                stopped = true
                pending.continuation.resume(throwing: HardwareActuatorError.emergencyStopped)
            } else if note == "hid_not_ready" {
                pending.continuation.resume(throwing: HardwareActuatorError.hidNotReady)
            } else {
                pending.continuation.resume(throwing: HardwareActuatorError.transportFailure(note.isEmpty ? "ESP32 拒绝执行该指令" : note))
            }

        case let .emergencyStop(source):
            stopped = true
            failAllPending(with: HardwareActuatorError.emergencyStopped)
            lifecycleHandler?(.physicalEmergencyStop(source: source))

        case let .resumed(source):
            stopped = false
            if let st = latestStatus {
                latestStatus = st.withEmergencyStopped(false)
            }
            lifecycleHandler?(.physicalResumed(source: source))

        case let .approvalDecision(id, decision):
            lifecycleHandler?(.physicalApprovalDecision(id: id, decision: decision))

        case .bleBondsCleared:
            handleDisconnect()
        }
    }

    private func expireReceipt(id: String) {
        guard let pending = pendingReceipts.removeValue(forKey: id) else { return }
        pending.continuation.resume(throwing: HardwareActuatorError.receiptTimeout(commandId: id))
    }

    private func failReceipt(id: String, error: any Error) {
        guard let pending = pendingReceipts.removeValue(forKey: id) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(throwing: error)
    }

    private func expireStatusWaiter(id: UInt64) {
        guard let w = pendingStatusWaiters.removeValue(forKey: id) else { return }
        w.continuation.resume(throwing: HardwareActuatorError.receiptTimeout(commandId: "status"))
    }

    private func failStatusWaiter(id: UInt64, error: any Error) {
        guard let w = pendingStatusWaiters.removeValue(forKey: id) else { return }
        w.timeoutTask.cancel()
        w.continuation.resume(throwing: error)
    }

    private func failAllPending(with error: any Error) {
        let items = pendingReceipts.values
        pendingReceipts.removeAll()
        for pending in items {
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: error)
        }
        let waiters = pendingStatusWaiters.values
        pendingStatusWaiters.removeAll()
        for w in waiters {
            w.timeoutTask.cancel()
            w.continuation.resume(throwing: error)
        }
    }
}
