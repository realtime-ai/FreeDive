import Foundation
import Testing
@testable import OhMyDiveCore

@Suite("OhMyDiveCore Tests")
struct OhMyDiveCoreTests {
    @Test("HID 0x0D 绝对坐标归一化转换边界准确")
    func hidCoordinateMapping() {
        #expect(HardwareAction.toHIDCoordinate(0.0) == 0)
        #expect(HardwareAction.toHIDCoordinate(1.0) == 32767)
        #expect(HardwareAction.toHIDCoordinate(0.5) == 16384)
        #expect(HardwareAction.toHIDCoordinate(-0.2) == 0)
        #expect(HardwareAction.toHIDCoordinate(1.5) == 32767)
    }

    @Test("高危拦截器能精准拦截支付、删除、密码与外发，并放行普通操作")
    func safetyGuardDetection() {
        let guardEngine = SafetyGuard(level: .highRiskOnly)

        let pay = guardEngine.evaluate(
            action: .tap(xNorm: 0.8, yNorm: 0.9, label: "确认支付 ¥38.00"),
            targetLabel: "确认支付 ¥38.00",
            screenContext: "美团外卖结算页",
            appName: "美团外卖"
        )
        #expect(pay?.category == .payment)

        let del = guardEngine.evaluate(
            action: .tap(xNorm: 0.5, yNorm: 0.5, label: "删除全部记录"),
            targetLabel: "删除全部记录",
            screenContext: "设置",
            appName: "备忘录"
        )
        #expect(del?.category == .deletion)

        let pwd = guardEngine.evaluate(
            action: .typeText(text: "123456"),
            targetLabel: "请输入支付密码",
            screenContext: "身份验证",
            appName: "银行"
        )
        #expect(pwd?.category == .credential)

        let safe = guardEngine.evaluate(
            action: .tap(xNorm: 0.89, yNorm: 0.91, label: "新建备忘录"),
            targetLabel: "新建备忘录",
            screenContext: "备忘录列表",
            appName: "备忘录"
        )
        #expect(safe == nil)
    }

    @Test("帧差引擎过滤静止画面与微小抖动，识别真实页面变化")
    func frameDiffFiltering() {
        var engine = FrameDiffEngine(gridWidth: 8, gridHeight: 8, pixelDeltaThreshold: 12, changedRatioThreshold: 0.05)
        let base = [UInt8](repeating: 100, count: 64)

        let first = engine.evaluate(lumaGrid: base)
        #expect(first.changed == true)

        // 仅 1 个格子变化（1.56% < 5%），模拟时钟或光标闪烁 -> 忽略
        var tinyBlink = base
        tinyBlink[0] = 220
        let second = engine.evaluate(lumaGrid: tinyBlink)
        #expect(second.changed == false)

        // 10 个格子变化（15.6% > 5%），模拟新弹窗/列表滚动 -> 触发上传
        var bigChange = base
        for i in 0..<10 { bigChange[i] = 210 }
        let third = engine.evaluate(lumaGrid: bigChange)
        #expect(third.changed == true)
        #expect(third.changedCells == 10)
    }

    @Test("MockHardwareActuator 支持越界校验、正常执行与急停锁死")
    func mockActuatorLifecycle() async throws {
        let mock = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)

        let ok = try await mock.execute(.tap(xNorm: 0.5, yNorm: 0.5, label: "中心"))
        #expect(ok.accepted == true)

        await #expect(throws: HardwareActuatorError.outOfBoundsCoordinate) {
            _ = try await mock.execute(.tap(xNorm: 1.2, yNorm: 0.5))
        }

        await mock.emergencyStop()
        await #expect(throws: HardwareActuatorError.emergencyStopped) {
            _ = try await mock.execute(.home)
        }
    }

    @Test("App Store 5.1.2 隐私弹窗门禁：未同意前禁止开启看屏，同意后立即可开")
    @MainActor
    func privacyConsentGate() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-test-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))

        #expect(store.hasAcceptedScreenPrivacyConsent == false)
        let startedBefore = store.requestStartScreenShare()
        #expect(startedBefore == false)
        #expect(store.showPrivacyConsentSheet == true)
        #expect(store.screenMetrics.isBroadcasting == false)

        store.acceptPrivacyConsentAndStartShare()
        #expect(store.hasAcceptedScreenPrivacyConsent == true)
        #expect(store.showPrivacyConsentSheet == false)
        #expect(store.screenMetrics.isBroadcasting == true)
    }

    @Test("Demo 模式下下单任务在支付按钮前自动暂停，批准后继续完成")
    @MainActor
    func demoOrderApprovalFlow() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-test-\(UUID().uuidString)")
        let mock = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let store = DiveSessionStore(actuator: mock, bridge: AppGroupBridge(directory: dir))
        store.mode = .demo

        await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下")
        #expect(store.pendingApproval?.category == .payment)
        #expect(store.activePlan?.isFinished == false)

        await store.resolveApproval(.allowOnce)
        #expect(store.pendingApproval == nil)
        #expect(store.activePlan?.isFinished == true)
        #expect(store.activePlan?.completedCount == 3)
    }

    @Test("AppGroupBridge 原子读写与灵动岛审批消费正常")
    func appGroupBridgeRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ipc-\(UUID().uuidString)")
        let bridge = AppGroupBridge(directory: dir)

        let metrics = ScreenShareMetrics(isBroadcasting: true, memoryMB: 19.4, framesSent: 12, framesSkippedStatic: 48, width: 540, height: 1170)
        try bridge.saveBroadcastMetrics(metrics)
        #expect(bridge.loadBroadcastMetrics() == metrics)

        let id = UUID()
        try bridge.writeApprovalDecision(SharedApprovalAction(approvalId: id, decision: .userTakeover))
        let consumed = bridge.consumeApprovalDecision()
        #expect(consumed?.approvalId == id)
        #expect(consumed?.decision == .userTakeover)
        #expect(bridge.consumeApprovalDecision() == nil)
    }

    @Test("iOS 27+ 进程内 ScreenCaptureKit 回调钩子与帧计数更新正常")
    @MainActor
    func inProcessScreenCaptureHook() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-sck-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))
        var pickerPresented = false
        store.onRequestNativeScreenShareStart = { pickerPresented = true }

        store.acceptPrivacyConsentAndStartShare()
        #expect(pickerPresented == true)

        store.recordCapturedFrame(sent: true, width: 540, height: 1170)
        store.recordCapturedFrame(sent: false, width: 540, height: 1170)
        #expect(store.screenMetrics.isBroadcasting == true)
        #expect(store.screenMetrics.framesSent == 1)
        #expect(store.screenMetrics.framesSkippedStatic == 1)
    }
}
