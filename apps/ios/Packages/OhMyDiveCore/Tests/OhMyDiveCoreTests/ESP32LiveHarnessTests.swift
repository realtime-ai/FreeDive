import Foundation
import LiveHarness
import Testing
@testable import OhMyDiveCore

/// 忠实模拟 M5Stack StopWatch (`dial_app.cpp` + `ble_hid_service.cpp`) 的本地 BLE GATT 传输桩：
/// 支持任意 MTU 写分片重组、随机分片 Notify 回传、模拟未加密/HID未就绪、物理按键 B 急停、
/// 物理按键 A 放行以及断连丢包。
private actor FakeESP32Transport: ESP32ByteTransport {
    nonisolated let channelName: String = "ble-gatt-sim"
    var linkConnected: Bool = true
    var chunkSize: Int = 20
    var notifyChunkSize: Int = 13

    var status = ESP32DeviceStatus(
        bleConnected: true,
        bleEncrypted: true,
        hidReady: true,
        gattSubscribed: true,
        emergencyStopped: false,
        wifiConnected: false,
        battery: 88,
        actionsSent: 0,
        freeHeap: 180_000
    )

    var autoReplyReceipts: Bool = true
    var dropStatusRepliesRemaining: Int = 0
    var rxAssembler = ESP32LineAssembler()
    var receivedLines: [String] = []
    var rawWriteChunkCount: Int = 0
    private var sink: (@Sendable (Data) async -> Void)?

    var isLinkConnected: Bool { linkConnected }
    var maxWriteChunkBytes: Int { chunkSize }

    func setNotifySink(_ sink: @escaping @Sendable (Data) async -> Void) {
        self.sink = sink
    }

    func setStatus(_ newStatus: ESP32DeviceStatus) {
        self.status = newStatus
    }

    func setAutoReplyReceipts(_ value: Bool) {
        self.autoReplyReceipts = value
    }

    func setDropStatusReplies(_ count: Int) {
        self.dropStatusRepliesRemaining = count
    }

    func setLinkConnected(_ value: Bool) {
        self.linkConnected = value
    }

    func writeChunk(_ data: Data) async throws {
        guard linkConnected else { throw HardwareActuatorError.disconnected }
        rawWriteChunkCount += 1
        let lines = rxAssembler.push(data)
        for line in lines {
            receivedLines.append(line)
            await handleFirmwareCommand(line)
        }
    }

    func pushEventToPhone(_ jsonLine: String) async {
        guard let sink, let data = (jsonLine + "\n").data(using: .utf8) else { return }
        // 按较小的 BLE MTU 切片推送，验证 iOS 侧换行分帧重组能力
        let step = max(1, notifyChunkSize)
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + step)
            await sink(data.subdata(in: offset..<end))
            offset = end
        }
    }

    private func handleFirmwareCommand(_ line: String) async {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["t"] as? String else { return }
        let id = (obj["id"] as? String) ?? ""

        switch type {
        case "status":
            if dropStatusRepliesRemaining > 0 {
                dropStatusRepliesRemaining -= 1
                return
            }
            let payload = """
            {"t":"status","product":"\(status.product)","hw":"\(status.hardware)","ble_connected":\(status.bleConnected),"ble_encrypted":\(status.bleEncrypted),"hid_ready":\(status.hidReady),"gatt_sub":\(status.gattSubscribed),"emergency_stopped":\(status.emergencyStopped),"wifi":\(status.wifiConnected),"battery":\(status.battery),"actions":\(status.actionsSent),"heap":\(status.freeHeap)}
            """
            await pushEventToPhone(payload)

        case "emergency_stop":
            status = ESP32DeviceStatus(
                bleConnected: status.bleConnected, bleEncrypted: status.bleEncrypted,
                hidReady: status.hidReady, gattSubscribed: status.gattSubscribed,
                emergencyStopped: true, wifiConnected: status.wifiConnected,
                battery: status.battery, actionsSent: status.actionsSent, freeHeap: status.freeHeap
            )
            await pushEventToPhone(#"{"t":"emergency_stop","source":"hardware_button"}"#)

        case "resume":
            status = ESP32DeviceStatus(
                bleConnected: status.bleConnected, bleEncrypted: status.bleEncrypted,
                hidReady: status.hidReady, gattSubscribed: status.gattSubscribed,
                emergencyStopped: false, wifiConnected: status.wifiConnected,
                battery: status.battery, actionsSent: status.actionsSent, freeHeap: status.freeHeap
            )
            await pushEventToPhone(#"{"t":"resumed","source":"hardware_button"}"#)

        case "approval":
            // 等待实体 A 键事件，不立即回 receipt
            break

        default:
            guard autoReplyReceipts else { return }
            if status.emergencyStopped {
                await pushEventToPhone(#"{"t":"receipt","id":"\#(id)","accepted":false,"latency_ms":0,"note":"emergency_stopped"}"#)
            } else if !status.isReadyForHIDInput {
                await pushEventToPhone(#"{"t":"receipt","id":"\#(id)","accepted":false,"latency_ms":0,"note":"hid_not_ready"}"#)
            } else {
                await pushEventToPhone(#"{"t":"receipt","id":"\#(id)","accepted":true,"latency_ms":14,"note":"ok"}"#)
            }
        }
    }
}

@Suite("ESP32 Companion Hardware + LiveHarness Integration")
struct ESP32LiveHarnessTests {

    private func makeConnectedPair(
        receiptTimeoutMs: Int = 1_500,
        requiresCalibration: Bool = true
    ) async -> (FakeESP32Transport, ESP32TransportActuator) {
        let transport = FakeESP32Transport()
        let actuator = ESP32TransportActuator(
            transport: transport,
            receiptTimeoutMs: receiptTimeoutMs,
            requiresCalibration: requiresCalibration
        )
        await transport.setNotifySink { chunk in
            await actuator.handleIncomingBytes(chunk)
        }
        return (transport, actuator)
    }

    @Test("1. 配对加密与 HID 就绪门禁：未加密或未订阅 HID 时拒绝输入并自动降级为指引")
    func pairingAndHIDReadinessGate() async throws {
        let (transport, actuator) = await makeConnectedPair()
        await transport.setStatus(ESP32DeviceStatus(
            bleConnected: true, bleEncrypted: false, hidReady: false,
            gattSubscribed: true, emergencyStopped: false, battery: 91
        ))

        let status = try await actuator.handleConnectedAndSubscribed()
        #expect(status.battery == 91)
        #expect(status.isReadyForHIDInput == false)
        #expect(await actuator.isReadyForAutomatedInput == false)

        await #expect(throws: HardwareActuatorError.hidNotReady) {
            _ = try await actuator.runCalibration()
        }

        let coordinator = MobileHarnessCoordinator()
        let caps = coordinator.resolveCapabilities(
            mode: .hardware,
            hasFrame: true,
            hardwareInputReady: await actuator.isReadyForAutomatedInput
        )
        #expect(caps == .guide)
        #expect(caps.allowsInput == false)
    }

    @Test("2. 校准与旋转失效保护：未校准拒绝执行，校准后解锁，横竖屏切换自动失效并转换坐标")
    func calibrationAndOrientationProtection() async throws {
        let (transport, actuator) = await makeConnectedPair()
        _ = try await actuator.handleConnectedAndSubscribed()

        // 已配对但尚未校准 -> 拒绝执行普通动作
        await #expect(throws: HardwareActuatorError.notCalibrated) {
            _ = try await actuator.execute(.tap(xNorm: 0.5, yNorm: 0.5, label: "按钮"))
        }

        // 执行靶心校准 -> 解锁
        let calReceipt = try await actuator.runCalibration()
        #expect(calReceipt.accepted == true)
        #expect(await actuator.isCalibratedForCurrentOrientation == true)
        #expect(await actuator.isReadyForAutomatedInput == true)

        // 校准后正常下发长文本（同时验证 20B BLE MTU 分片发送与重组）
        let typeReceipt = try await actuator.execute(.typeText(text: "这是一段超过二十字节的中文测试文本，验证 BLE MTU 分片与回执"))
        #expect(typeReceipt.accepted == true)
        #expect(await transport.rawWriteChunkCount >= 4)

        // 发生横屏旋转 -> 校准立即失效，必须重新校准
        await actuator.setOrientation(.landscapeLeft)
        #expect(await actuator.isCalibratedForCurrentOrientation == false)
        await #expect(throws: HardwareActuatorError.notCalibrated) {
            _ = try await actuator.execute(.tap(xNorm: 0.2, yNorm: 0.8))
        }

        // 校验横屏坐标变换 (x=0.2, y=0.8) -> landscapeLeft (1 - y, x) = (0.2, 0.2)
        let mapped = ScreenOrientation.landscapeLeft.toHIDNormalized(x: 0.2, y: 0.8)
        #expect(abs(mapped.x - 0.2) < 1e-6)
        #expect(abs(mapped.y - 0.2) < 1e-6)
    }

    @Test("3. 回执超时保护：ESP32 未返回回执时在限定时间内失败，绝不永久阻塞")
    func receiptTimeoutProtection() async throws {
        let (transport, actuator) = await makeConnectedPair(receiptTimeoutMs: 120, requiresCalibration: false)
        _ = try await actuator.handleConnectedAndSubscribed()
        await transport.setAutoReplyReceipts(false)

        do {
            _ = try await actuator.execute(.tap(xNorm: 0.5, yNorm: 0.5))
            Issue.record("Expected receiptTimeout")
        } catch HardwareActuatorError.receiptTimeout {
            // pass
        }
    }

    @Test("4. 物理 B 键急停打断在途动作并锁死后续执行，解除急停后恢复")
    func physicalButtonBEmergencyStopCancelsInFlight() async throws {
        let (transport, actuator) = await makeConnectedPair(receiptTimeoutMs: 2_000, requiresCalibration: false)
        _ = try await actuator.handleConnectedAndSubscribed()
        await transport.setAutoReplyReceipts(false)

        let inFlight = Task {
            try await actuator.execute(.tap(xNorm: 0.4, yNorm: 0.6, label: "提交"))
        }
        try await Task.sleep(for: .milliseconds(35))

        // 模拟用户按下 StopWatch 蓝色 B 键
        await transport.pushEventToPhone(#"{"t":"emergency_stop","source":"hardware_button"}"#)

        do {
            _ = try await inFlight.value
            Issue.record("In-flight action must fail immediately on physical emergency stop")
        } catch HardwareActuatorError.emergencyStopped {
            // pass
        }

        // 后续任何指令都被立刻锁死拒绝
        await #expect(throws: HardwareActuatorError.emergencyStopped) {
            _ = try await actuator.execute(.home)
        }

        // 恢复后重新允许执行
        await transport.setAutoReplyReceipts(true)
        try await actuator.resumeFromEmergencyStop()
        let ok = try await actuator.execute(.home)
        #expect(ok.accepted == true)
    }

    @Test("4b. 实体急停不回声锁死，App 发起急停只发一次，恢复后可继续输入")
    @MainActor
    func sessionDoesNotEchoEmergencyStop() async throws {
        let (transport, actuator) = await makeConnectedPair(requiresCalibration: false)
        _ = try await actuator.handleConnectedAndSubscribed()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: directory))
        await store.attachESP32Actuator(actuator)

        await transport.pushEventToPhone(#"{"t":"emergency_stop","source":"hardware_button"}"#)
        for _ in 0..<50 where !store.hardwareEmergencyStopped {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.hardwareEmergencyStopped)
        #expect(store.latestESP32Status?.emergencyStopped == true)
        #expect(await transport.receivedLines.count == 1)
        await #expect(throws: HardwareActuatorError.emergencyStopped) {
            _ = try await actuator.execute(.home)
        }

        await transport.pushEventToPhone(#"{"t":"resumed","source":"hardware_button"}"#)
        for _ in 0..<50 where store.hardwareEmergencyStopped {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!store.hardwareEmergencyStopped)
        #expect(store.blePhase == .connected)
        let receipt = try await actuator.execute(.home)
        #expect(receipt.accepted)

        await store.emergencyStopAll()
        try await Task.sleep(for: .milliseconds(30))
        let stops = await transport.receivedLines.filter { $0.contains(#""t":"emergency_stop""#) }
        #expect(stops.count == 1)
    }

    @Test("4c. 重开 App 首包 status 丢包时自动退避重试握手，不再卡死在「正在握手」")
    @MainActor
    func relaunchHandshakeRetriesWhenFirstStatusDrops() async throws {
        let (transport, actuator) = await makeConnectedPair(receiptTimeoutMs: 120, requiresCalibration: false)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: directory))
        await store.attachESP32Actuator(actuator)

        // 模拟重开 App 时前 2 次 status 回复因 ESP32 CCCD 尚未就绪被丢弃，第 3 次恢复
        await transport.setDropStatusReplies(2)
        let status = try await actuator.performHandshakeWithRetry(
            maxAttempts: 4,
            initialDelayMs: 10,
            retryDelayMs: 25
        )
        #expect(status.isReadyForHIDInput == true)
        #expect(await actuator.isConnected == true)

        for _ in 0..<50 where store.blePhase != .connected {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.blePhase == .connected)
        let statusRequests = await transport.receivedLines.filter { $0.contains(#""t":"status""#) }
        #expect(statusRequests.count == 3)
    }

    @Test("5. 物理 A 键远程高危放行 + 断连零重放与重连恢复（全链路 DiveSessionStore）")
    @MainActor
    func physicalButtonAApprovalAndDisconnectRecovery() async throws {
        struct PaymentStepRemotePlanner: MobilePlanning {
            func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
                MobilePlanOutput(
                    planTitle: "外卖付款确认",
                    reply: "检测到付款按钮，等待你确认。",
                    steps: [
                        PlanStep(
                            title: "停在付款按钮前等待确认",
                            detail: "准备点击「确认支付 ¥38.00」",
                            action: .tap(xNorm: 0.80, yNorm: 0.92, label: "确认支付 ¥38.00"),
                            targetApp: "美团外卖",
                            targetLabel: "确认支付 ¥38.00"
                        )
                    ],
                    source: .remoteLLM
                )
            }
            func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
        }

        let (transport, actuator) = await makeConnectedPair(receiptTimeoutMs: 2_000, requiresCalibration: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-esp32-\(UUID().uuidString)")
        let store = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            planner: PaymentStepRemotePlanner()
        )
        await store.attachESP32Actuator(actuator)

        // 1) 完成配对握手与校准，并提供真实实时屏幕帧
        _ = try await actuator.handleConnectedAndSubscribed()
        try await Task.sleep(for: .milliseconds(40))
        #expect(store.mode == .hardware)
        #expect(store.hardwareStatus.isConnected == true)
        #expect(store.hardwareStatus.batteryPercent == 88)

        await store.runCalibrationTap()
        #expect(store.calibration.passed == true)
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([0xFF, 0xD8, 0xFF]), frameHash: 0xCAFE_1234)

        // 2) 付款步骤自动在支付前暂停，并向 StopWatch 推送 approval 卡片
        await store.submitUserPrompt("确认支付这笔订单")
        #expect(store.pendingApproval?.category == .payment)
        let approvalID = try #require(store.pendingApproval?.id.uuidString)
        let sentLines = await transport.receivedLines
        #expect(sentLines.contains { $0.contains(#""t":"approval""#) && $0.contains(approvalID) })

        // 3) 模拟用户在 StopWatch 上按下黄色 A 键放行（同帧未变化 -> 放行执行）
        await transport.pushEventToPhone(#"{"t":"approval_decision","id":"\#(approvalID)","decision":"allow_once"}"#)
        try await Task.sleep(for: .milliseconds(80))
        #expect(store.pendingApproval == nil)
        #expect(store.activePlan?.isFinished == true)
        #expect(store.activePlan?.completedCount == 1)

        // 4) 模拟在途动作时 BLE 突然断连 -> 立刻失败，校准失效，绝不重放
        await transport.setAutoReplyReceipts(false)
        let beforeDisconnectCount = await transport.receivedLines.count
        let pendingTap = Task {
            try await actuator.execute(.tap(xNorm: 0.3, yNorm: 0.3))
        }
        try await Task.sleep(for: .milliseconds(35))
        await transport.setLinkConnected(false)
        await actuator.handleDisconnect()

        do {
            _ = try await pendingTap.value
            Issue.record("Disconnect must fail in-flight command without replay")
        } catch HardwareActuatorError.disconnected {
            // pass
        }

        try await Task.sleep(for: .milliseconds(40))
        #expect(store.hardwareStatus.isConnected == false)
        #expect(store.calibration.passed == false)

        // 5) 模拟重连 -> 仅重发 status 握手，绝不重发断开前的 tap；重新校准后恢复执行
        await transport.setLinkConnected(true)
        await transport.setAutoReplyReceipts(true)
        _ = try await actuator.handleConnectedAndSubscribed()
        let linesAfterReconnect = await transport.receivedLines
        let newlySent = Array(linesAfterReconnect.dropFirst(beforeDisconnectCount))
        // 只应包含断开前的那 1 次 tap + 重连后的 1 次 status，绝无重复 tap
        #expect(newlySent.filter { $0.contains(#""t":"tap""#) }.count == 1)
        #expect(newlySent.last?.contains(#""t":"status""#) == true)

        await store.runCalibrationTap()
        #expect(store.calibration.passed == true)
        let recovered = try await actuator.execute(.tap(xNorm: 0.6, yNorm: 0.6))
        #expect(recovered.accepted == true)
    }

    @Test("6. 共享 LiveHarness 边界：强制单步看图禁连发、拒绝桌面动作、无控件树看门狗可恢复")
    @MainActor
    func sharedLiveHarnessMobileContract() async throws {
        let (_, actuator) = await makeConnectedPair(requiresCalibration: false)
        _ = try await actuator.handleConnectedAndSubscribed()

        let executor = MobileActionExecutor(hardwareActuator: actuator)
        var coordinator = MobileHarnessCoordinator(
            watchdogConfig: .init(noProgressThreshold: 2, postSwitchGraceSteps: 3)
        )

        let caps = coordinator.resolveCapabilities(mode: .hardware, hasFrame: true, hardwareInputReady: true)
        #expect(caps == .visual)
        #expect(caps.allowsInput == true)
        #expect(caps.allowsChaining == false)

        let ctx = MobileExecutionContext(mode: .hardware, appName: "备忘录")

        // 单步点击 0...1000 映射成功
        try await caps.dispatch(.click(elementId: nil, x: 500, y: 250, label: "新建"),
                                to: executor, context: ctx, chained: false) {}
        #expect(executor.lastReceipt?.accepted == true)

        // 尝试连发第 2 步 -> LiveHarness StepCapabilities 直接拒绝
        await #expect(throws: DispatchRejection.freshObservationRequired) {
            try await caps.dispatch(.type(text: "hello", elementId: nil, x: nil, y: nil, submit: false),
                                    to: executor, context: ctx, chained: true) {}
        }

        // 尝试下发桌面专属动作（runShell / AX elementId）-> MobileActionExecutor 拒绝
        await #expect(throws: MobileDispatchError.unsupportedAction("执行命令「ls」")) {
            try await caps.dispatch(.runShell(command: "ls"), to: executor, context: ctx, chained: false) {}
        }

        // 验证无控件树（controlFingerprint == nil）下看门狗停滞检测与视觉恢复清零
        let turn = coordinator.beginTurn(goal: "整理备忘录", mode: .hardware, wasWorking: false)
        _ = coordinator.recordExecutedStep(generation: turn.generation, action: .click(elementId: nil, x: 100, y: 100, label: "A"), screenHash: 10, appName: "备忘录", succeeded: true)
        _ = coordinator.recordExecutedStep(generation: turn.generation, action: .click(elementId: nil, x: 100, y: 100, label: "A"), screenHash: 10, appName: "备忘录", succeeded: true)
        let stall = coordinator.recordExecutedStep(generation: turn.generation, action: .click(elementId: nil, x: 100, y: 100, label: "A"), screenHash: 10, appName: "备忘录", succeeded: true)
        if case .switchStrategy = stall {} else {
            Issue.record("Expected visual stall to trigger strategy switch")
        }
        #expect(coordinator.watchdog.strategySwitchCount == 1)

        // 连续两步不同视觉动作推进画面 -> 重试计数清零
        _ = coordinator.recordExecutedStep(generation: turn.generation, action: .click(elementId: nil, x: 200, y: 200, label: "B"), screenHash: 20, appName: "备忘录", succeeded: true)
        _ = coordinator.recordExecutedStep(generation: turn.generation, action: .scroll(direction: .down, amount: 3, x: nil, y: nil), screenHash: 30, appName: "备忘录", succeeded: true)
        #expect(coordinator.watchdog.strategySwitchCount == 0)
    }
}
