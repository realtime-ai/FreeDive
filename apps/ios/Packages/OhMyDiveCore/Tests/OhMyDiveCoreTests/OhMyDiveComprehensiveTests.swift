import CoreGraphics
import CoreText
import Foundation
import ImageIO
import LiveHarness
import Testing
import UniformTypeIdentifiers
@testable import OhMyDiveCore

private actor MockHTTPTransport: HTTPTransport {
    var nextStatusCode: Int = 200
    var nextBody: Data = Data()
    var nextError: (any Error)?
    var capturedRequests: [URLRequest] = []

    func configure(statusCode: Int = 200, jsonString: String) {
        self.nextStatusCode = statusCode
        self.nextBody = Data(jsonString.utf8)
        self.nextError = nil
    }

    func configureError(_ error: any Error) {
        self.nextError = error
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        capturedRequests.append(request)
        if let err = nextError {
            throw err
        }
        let url = request.url ?? URL(string: "https://example.com")!
        let resp = HTTPURLResponse(url: url, statusCode: nextStatusCode, httpVersion: nil, headerFields: nil)!
        return (nextBody, resp)
    }
}

private struct StubTextRecognizer: ScreenTextRecognizing {
    let lines: [ScreenOCRLine]
    func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] {
        lines
    }
}

/// 使用 CoreText 生成包含清晰可读文字的真实白底黑字 JPEG，端到端实测 Apple Vision OCR。
private func makeTestTextJPEG(text: String) -> Data? {
    #if canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
    let width = 640
    let height = 220
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
        NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrStr)
    ctx.textPosition = CGPoint(x: 40, y: 90)
    CTLineDraw(line, ctx)

    guard let image = ctx.makeImage() else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return out as Data
    #else
    return nil
    #endif
}

@Suite("OhMyDive iOS Full Feature Verification")
struct OhMyDiveComprehensiveTests {

    // MARK: - Item 2: ScreenCaptureKit YUV/BGRA FrameDiff + Hash + OCR Hook

    @Test("Item 2: YUV 亮度平面抽样、状态栏免疫哈希与帧回传 OCR 管线")
    @MainActor
    func yuvFrameDiffHashAndOCRPipeline() async throws {
        var diff = FrameDiffEngine(gridWidth: 8, gridHeight: 8, pixelDeltaThreshold: 12, changedRatioThreshold: 0.05)

        // 构造 16x16 单通道 Y 平面（带每行 4 字节 stride padding）
        let w = 16, h = 16, stride = 20
        var yPlane = [UInt8](repeating: 80, count: stride * h)
        let grid1 = diff.sampleLumaGrid(fromYPlane: yPlane, width: w, height: h, bytesPerRow: stride)
        #expect(grid1.count == 64)
        #expect(diff.evaluate(lumaGrid: grid1).changed == true)
        let hash1 = diff.computeFrameHash(lumaGrid: grid1, skipTopRows: 2)

        // 仅改动顶部状态栏（前 2 行）不应改变 skipTopRows=2 的感知哈希
        var gridTopClock = grid1
        for i in 0..<16 { gridTopClock[i] = 240 }
        let hashTopClock = diff.computeFrameHash(lumaGrid: gridTopClock, skipTopRows: 2)
        #expect(hash1 == hashTopClock)

        // 改动主体区域应产生不同帧差与哈希
        for row in 6..<14 {
            for col in 0..<w { yPlane[row * stride + col] = 220 }
        }
        let grid2 = diff.sampleLumaGrid(fromYPlane: yPlane, width: w, height: h, bytesPerRow: stride)
        #expect(diff.evaluate(lumaGrid: grid2).changed == true)
        let hash2 = diff.computeFrameHash(lumaGrid: grid2, skipTopRows: 2)
        #expect(hash2 != hash1)

        // 验证 recordCapturedFrame 保存 JPEG、更新 frameHash 并自动异步触发 OCR
        let stubLines = [
            ScreenOCRLine(text: "确认支付 ¥38.00", box: ScreenNormRect(x: 0.6, y: 0.85, width: 0.35, height: 0.06)),
            ScreenOCRLine(text: "美团外卖", box: ScreenNormRect(x: 0.1, y: 0.08, width: 0.3, height: 0.05))
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ocr-\(UUID().uuidString)")
        let store = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            textRecognizer: StubTextRecognizer(lines: stubLines)
        )
        let sampleJPEG = try #require(makeTestTextJPEG(text: "OHMYDIVE"))
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: sampleJPEG, frameHash: hash2)
        try await Task.sleep(for: .milliseconds(60))

        #expect(store.latestFrameJPEG == sampleJPEG)
        #expect(store.latestFrameHash == hash2)
        // 验证自动按阅读顺序排列（顶部 "美团外卖" 在底部 "确认支付" 之前）
        #expect(store.latestScreenText.map(\.text) == ["美团外卖", "确认支付 ¥38.00"])
        let promptStr = ScreenOCRFormatter.formatPrompt(store.latestScreenText)
        #expect(promptStr.contains("#1 \"美团外卖\""))
        #expect(promptStr.contains("#2 \"确认支付 ¥38.00\""))
    }

    // MARK: - Item 3: Real AI Planner (Remote LLM + OCR Fallback + Connection Test)

    @Test("Item 3: 云端大模型 JSON 规划、拒绝桌面动作、错误平稳回退与连接测试")
    @MainActor
    func hybridMobilePlannerRemoteAndFallback() async throws {
        let http = MockHTTPTransport()
        let planner = HybridMobilePlanner(http: http)

        // 1) 正常 JSON（带 Markdown 代码块），含合法 tap + 非法 shell（应被过滤掉）
        let modelJSON = """
        ```json
        {
          "title": "打开设置蓝牙",
          "reply": "我已看到当前界面，帮你点开蓝牙设置。",
          "steps": [
            {
              "title": "点击蓝牙项",
              "detail": "点击屏幕中的蓝牙菜单",
              "target_app": "设置",
              "target_label": "蓝牙",
              "action": {"type": "tap", "x": 500, "y": 420, "label": "蓝牙"}
            },
            {
              "title": "非法桌面命令",
              "detail": "尝试执行 shell",
              "target_app": "Terminal",
              "action": {"type": "shell", "command": "rm -rf /"}
            }
          ]
        }
        ```
        """
        let envelope: [String: Any] = [
            "choices": [
                ["message": ["content": modelJSON]]
            ]
        ]
        let envelopeData = try JSONSerialization.data(withJSONObject: envelope)
        await http.configure(statusCode: 200, jsonString: String(decoding: envelopeData, as: UTF8.self))

        let input = MobilePlanInput(
            goal: "帮我打开蓝牙",
            mode: .demo,
            screenLines: [ScreenOCRLine(text: "蓝牙", box: ScreenNormRect(x: 0.4, y: 0.4, width: 0.2, height: 0.04))],
            screenJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            recentMessages: [],
            textInputStrategy: .hidUnicode,
            aiConfig: AIConfig(),
            apiKey: "sk-test-123",
            cloudHost: "ohmydive.dot.cc"
        )
        let out = await planner.plan(input)
        #expect(out.source == .remoteLLM)
        #expect(out.planTitle == "打开设置蓝牙")
        #expect(out.modelUsed == "deepseek-flash")
        #expect(out.steps.count == 2)
        if case let .tap(x, y, label) = out.steps[0].action {
            #expect(abs(x - 0.5) < 0.001)
            #expect(abs(y - 0.42) < 0.001)
            #expect(label == "蓝牙")
        } else {
            Issue.record("Expected translated tap action")
        }
        // 非法 shell 动作必须被安全过滤为 nil
        #expect(out.steps[1].action == nil)

        // 验证默认使用 deepseek-flash + 关闭思考 + json_object + Base64 截图 + Bearer Token
        let sentReq = try #require(await http.capturedRequests.first)
        #expect(sentReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-123")
        let reqObj = try #require(try JSONSerialization.jsonObject(with: sentReq.httpBody ?? Data()) as? [String: Any])
        #expect(reqObj["model"] as? String == "deepseek-flash")
        #expect((reqObj["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect((reqObj["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        let reqBody = String(decoding: sentReq.httpBody ?? Data(), as: UTF8.self)
        #expect(reqBody.contains("蓝牙"))
        #expect(reqBody.contains("data:image/jpeg;base64,"))

        // 2) HTTP 500 时平稳回退端侧 Vision OCR（不崩溃、不丢上下文）
        await http.configure(statusCode: 500, jsonString: "upstream unavailable")
        let fallbackOut = await planner.plan(input)
        #expect(fallbackOut.source == .onDeviceVision)
        #expect(fallbackOut.fallbackNotice?.contains("HTTP 500") == true)
        #expect(fallbackOut.reply.contains("蓝牙"))

        // 3) testConnection 成功（带 thinking disabled 与响应模型名）与缺 Key 报错
        let okResp = #"{"model":"deepseek-flash","choices":[{"message":{"content":"OK"}}]}"#
        await http.configure(statusCode: 200, jsonString: okResp)
        let testMsg = try await planner.testConnection(config: AIConfig(), apiKey: "sk-test-123")
        #expect(testMsg.contains("连接正常"))
        #expect(testMsg.contains("deepseek-flash"))
        let testReq = try #require(await http.capturedRequests.last)
        let testObj = try #require(try JSONSerialization.jsonObject(with: testReq.httpBody ?? Data()) as? [String: Any])
        #expect(testObj["model"] as? String == "deepseek-flash")
        #expect((testObj["thinking"] as? [String: Any])?["type"] as? String == "disabled")

        await #expect(throws: PlannerConnectionError.missingAPIKey) {
            _ = try await planner.testConnection(config: AIConfig(), apiKey: "   ")
        }
    }

    // MARK: - Item 4: Real Voice Input & Urgent Voice Stop

    @Test("Item 4: 语音听写提交、权限拒绝提示与执行中语音急停")
    @MainActor
    func voiceInputAndUrgentVoiceStop() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-voice-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))
        var startCount = 0
        var stopCount = 0
        store.onRequestVoiceStart = { startCount += 1 }
        store.onRequestVoiceStop = { stopCount += 1 }

        // 开始录音 -> 收到实时文字 -> 点发送提交任务
        store.toggleVoiceInput()
        #expect(startCount == 1)
        #expect(store.isVoiceListening == true)

        await store.handleVoicePartialTranscript("帮我点一杯少冰美式")
        #expect(store.voiceTranscript == "帮我点一杯少冰美式")

        store.mode = .demo
        await store.commitVoiceTranscript("帮我点一杯少冰美式")
        #expect(store.pendingApproval?.category == .payment)
        #expect(store.isExecuting == true)

        // 执行中再次开启语音并喊出「别动停止」-> 立刻触发紧急停止
        store.toggleVoiceInput()
        await store.handleVoicePartialTranscript("快停止别动")
        #expect(store.isExecuting == false)
        #expect(store.pendingApproval == nil)
        #expect(store.statusBanner?.contains("语音急停") == true)
        #expect(stopCount >= 1)

        // 权限被拒绝时给出明确错误并退出录音态
        store.reportVoiceError("未获得麦克风权限")
        #expect(store.isVoiceListening == false)
        #expect(store.voiceError == "未获得麦克风权限")
        #expect(store.statusBanner == "未获得麦克风权限")
    }

    // MARK: - Item 5: ActivityKit Live Activity Sync & AppGroup Return Path

    @Test("Item 5: 灵动岛实时同步回调与锁屏审批/急停指令回传闭环")
    @MainActor
    func liveActivitySyncAndExtensionRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-la-\(UUID().uuidString)")
        let bridge = AppGroupBridge(directory: dir)
        let store = DiveSessionStore(
            actuator: MockHardwareActuator(connected: true, simulatedLatencyMs: 0),
            bridge: bridge
        )
        store.mode = .demo

        var snapshots: [SharedLiveActivitySnapshot] = []
        store.onLiveActivitySync = { snapshots.append($0) }

        await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下")
        let pending = try #require(store.pendingApproval)
        #expect(snapshots.contains { $0.pendingApproval?.id == pending.id })

        // 模拟灵动岛按钮点击「我来接手」通过 AppGroupBridge 回传
        try bridge.writeApprovalDecision(SharedApprovalAction(approvalId: pending.id, decision: .userTakeover))
        await store.pollSharedExtensionCommands()
        #expect(store.pendingApproval == nil)
        #expect(store.isExecuting == false)
        #expect(snapshots.last?.isRunning == false)

        // 再模拟锁屏点击「停止」
        await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下")
        #expect(store.isExecuting == true)
        try bridge.signalStop()
        await store.pollSharedExtensionCommands()
        #expect(store.isExecuting == false)
        #expect(store.statusBanner?.contains("灵动岛") == true)
    }

    // MARK: - Item 6: SafetyGuard All Branches & EveryAction Mode

    @Test("Item 6: 安全护栏 4 类高危、每步确认模式与拒绝停止分支")
    @MainActor
    func safetyGuardEveryActionAndDenyBranch() async {
        let strictGuard = SafetyGuard(level: .everyAction)
        let ordinaryTap = strictGuard.evaluate(
            action: .tap(xNorm: 0.2, yNorm: 0.3, label: "下一步"),
            targetLabel: "下一步",
            screenContext: "引导页",
            appName: "备忘录"
        )
        #expect(ordinaryTap?.category == .manualConfirm)

        let normalGuard = SafetyGuard(level: .highRiskOnly)
        let extSend = normalGuard.evaluate(
            action: .tap(xNorm: 0.9, yNorm: 0.9, label: "发送消息"),
            targetLabel: "发送消息",
            screenContext: "微信",
            appName: "微信"
        )
        #expect(extSend?.category == .externalSend)

        // 验证拒绝并停止分支
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-deny-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: MockHardwareActuator(connected: true, simulatedLatencyMs: 0),
            bridge: AppGroupBridge(directory: dir)
        )
        store.mode = .demo
        await store.submitUserPrompt("帮我点一杯少冰美式")
        #expect(store.pendingApproval?.category == .payment)
        await store.resolveApproval(.denyAndStop)
        #expect(store.isExecuting == false)
        #expect(store.activePlan?.steps.last?.state == .cancelled)
    }

    // MARK: - Item 7: ESP32 Per-Channel HID Status + AssistiveTouch Hint + BLE Phases

    @Test("Item 7: ESP32 按通道订阅状态解码、AssistiveTouch 提示与蓝牙状态同步")
    @MainActor
    func esp32PerChannelStatusAndBLEPhase() throws {
        // 解析与固件 dial_app.cpp 完全一致的完整状态 JSON（含 sub_touch=false）
        let line = #"{"t":"status","product":"OhMyDive-Click","hw":"M5StopWatch-ESP32S3","ui":"lvgl","ble_connected":true,"ble_encrypted":true,"hid_ready":true,"sub_touch":false,"sub_kbd":true,"sub_consumer":true,"sub_mouse":false,"gatt_sub":true,"emergency_stopped":false,"wifi":false,"battery":92,"actions":7,"heap":165000}"#
        let decoded = try #require(ESP32WireProtocol.decodeEventLine(line))
        guard case let .status(st) = decoded else {
            Issue.record("Expected status event")
            return
        }
        #expect(st.uiMode == "lvgl")
        #expect(st.subTouch == false)
        #expect(st.subKeyboard == true)
        #expect(st.subConsumer == true)
        #expect(st.subMouse == false)
        #expect(st.needsAssistiveTouchHint == true)
        #expect(st.withEmergencyStopped(true).subKeyboard == true)

        // 验证蓝牙关闭 / 无权限反馈
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ble-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))
        store.updateBLEPhase(.poweredOff, banner: "系统蓝牙尚未开启")
        #expect(store.blePhase == .poweredOff)
        #expect(store.hardwareStatus.isConnected == false)
        #expect(store.statusBanner == "系统蓝牙尚未开启")
    }

    // MARK: - Item 8: Demo Virtual Phone Canvas + Status Banner

    @Test("Item 8: Demo 虚拟手机画布实时记录点击波纹、文字输入与高危高亮")
    @MainActor
    func demoVirtualCanvasUpdates() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-demo-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: MockHardwareActuator(connected: true, simulatedLatencyMs: 0),
            bridge: AppGroupBridge(directory: dir)
        )
        store.mode = .demo

        await store.submitUserPrompt("在备忘录新建购物清单")
        #expect(store.demoCanvas.typedBuffer.contains("购物清单"))
        #expect(store.demoCanvas.rippleSequence >= 1)
        #expect(store.demoCanvas.lastTapPoint != nil)

        await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下")
        #expect(store.demoCanvas.highlightPaymentButton == true)
        #expect(store.demoCanvas.actionLog.contains { $0.contains("拦截") })

        store.dismissStatusBanner()
        #expect(store.statusBanner == nil)
    }

    // MARK: - Item 9: Preferences & Keychain Persistence Across Restarts

    @Test("Item 9: UserDefaults 设置持久化、自定义技能增删与密钥安全隔离")
    @MainActor
    func preferencesAndSecretPersistenceAcrossRestart() throws {
        let suiteName = "cc.dot.ohmydive.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let prefsStore = UserDefaultsPreferencesStore(suiteName: suiteName)
        let secretStore = InMemorySecretStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-persist-\(UUID().uuidString)")

        // 第 1 次启动：修改所有配置 + 保存 Key + 新增自定义技能
        let s1 = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            preferencesStore: prefsStore,
            secretStore: secretStore
        )
        s1.hasAcceptedScreenPrivacyConsent = true
        s1.darkThemePreferred = false
        s1.safetyLevel = .everyAction
        s1.textInputStrategy = .pasteboard
        s1.hardwareStatus.touchMode = .assistiveMouse
        s1.cloudConfig.mqttHost = "custom.ohmydive.test"
        s1.aiConfig.model = "deepseek-reasoner"
        s1.aiConfig.sendScreenImage = true
        s1.addCustomSkill(title: "早报总结", prompt: "帮我总结早报重点", requiresHardware: false)
        try s1.saveAPIKey("sk-secret-value-999")

        // 验证 API Key 绝未明文写入 UserDefaults 偏好快照
        let rawDefaults = UserDefaults(suiteName: suiteName)?.data(forKey: UserDefaultsPreferencesStore.storageKey)
        let rawString = rawDefaults.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        #expect(!rawString.contains("sk-secret-value-999"))

        // 第 2 次冷启动：新实例自动恢复全部状态
        let s2 = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            preferencesStore: prefsStore,
            secretStore: secretStore
        )
        #expect(s2.hasAcceptedScreenPrivacyConsent == true)
        #expect(s2.darkThemePreferred == false)
        #expect(s2.safetyLevel == .everyAction)
        #expect(s2.textInputStrategy == .pasteboard)
        #expect(s2.hardwareStatus.touchMode == .assistiveMouse)
        #expect(s2.cloudConfig.mqttHost == "custom.ohmydive.test")
        #expect(s2.aiConfig.model == "deepseek-reasoner")
        #expect(s2.aiConfig.sendScreenImage == true)
        #expect(s2.hasAPIKey == true)
        #expect(s2.skills.first?.title == "早报总结")

        // 删除自定义技能并清除 Key 后再次重启验证生效
        let customID = try #require(s2.skills.first(where: \.isCustom)?.id)
        s2.deleteCustomSkill(id: customID)
        try s2.clearAPIKey()

        let s3 = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            preferencesStore: prefsStore,
            secretStore: secretStore
        )
        #expect(s3.hasAPIKey == false)
        #expect(s3.skills.contains(where: { $0.title == "早报总结" }) == false)
    }

    @Test("Item 2+3 实测: Apple Vision 端侧真实 OCR 识别图片文字 + Watchdog 画面停滞保护")
    @MainActor
    func realAppleVisionOCRAndWatchdogGuard() async throws {
        // 1) 真实调用 Apple Vision VNRecognizeTextRequest 识别 CoreText 绘制的 JPEG
        let jpeg = try #require(makeTestTextJPEG(text: "OHMYDIVE 2026"))
        let lines = await AppleVisionTextRecognizer().recognizeText(inJPEG: jpeg)
        let combined = lines.map(\.text).joined(separator: " ").uppercased()
        #expect(combined.contains("OHMYDIVE"))
        #expect(combined.contains("2026"))

        // 2) 验证重复点击静止画面触发 LiveHarness ProgressWatchdog 自动停下
        struct RepeatingTapPlanner: MobilePlanning {
            func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
                let steps = (0..<6).map { i in
                    PlanStep(
                        title: "重复点击同位置 #\(i + 1)",
                        detail: "测试看门狗停滞检测",
                        action: .tap(xNorm: 0.5, yNorm: 0.5, label: "刷新"),
                        targetApp: "演示"
                    )
                }
                return MobilePlanOutput(planTitle: "看门狗测试", reply: "", steps: steps, source: .offlineDemo)
            }
            func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-wd-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: MockHardwareActuator(connected: true, simulatedLatencyMs: 0),
            bridge: AppGroupBridge(directory: dir),
            planner: RepeatingTapPlanner()
        )
        store.mode = .demo
        // 固定非零画面哈希模拟界面卡死完全没变化
        store.latestFrameHash = 0xDEAD_BEEF
        await store.submitUserPrompt("测试卡死检测")
        #expect(store.harness.watchdog.strategySwitchCount >= 1 || store.statusBanner?.contains("看门狗") == true || store.statusBanner?.contains("暂停") == true)
    }

    // MARK: - Review Findings 1~5 Safety Regression Suite

    private actor RecordingRemotePlanner: MobilePlanning {
        var lastInput: MobilePlanInput?
        var callCount: Int = 0
        let label: String
        let stepCount: Int

        init(label: String, stepCount: Int = 1) {
            self.label = label
            self.stepCount = stepCount
        }

        func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
            lastInput = input
            callCount += 1
            return MobilePlanOutput(
                planTitle: "Remote Plan #\(callCount)",
                reply: "",
                steps: (0..<stepCount).map { idx in
                    PlanStep(
                        title: "\(label) #\(idx + 1)",
                        detail: label,
                        action: .tap(xNorm: 0.4, yNorm: 0.6, label: label),
                        targetApp: "Fixture",
                        targetLabel: label
                    )
                },
                source: .remoteLLM
            )
        }

        func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
    }

    private struct DelayedTextRecognizer: ScreenTextRecognizing {
        let delayMs: Int
        let lines: [ScreenOCRLine]
        func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] {
            try? await Task.sleep(for: .milliseconds(delayMs))
            return lines
        }
    }

    @Test("Review #1: 停止屏幕共享立即清空画面/OCR/哈希，丢弃在途 OCR 与迟到帧")
    @MainActor
    func review1StoppingShareRevokesCacheAndDropsInFlight() async throws {
        let planner = RecordingRemotePlanner(label: "Settings")
        let slowOCR = DelayedTextRecognizer(
            delayMs: 60,
            lines: [ScreenOCRLine(text: "绝密内容", box: ScreenNormRect(x: 0.1, y: 0.1, width: 0.4, height: 0.05))]
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-r1-\(UUID().uuidString)")
        let store = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            planner: planner,
            textRecognizer: slowOCR
        )

        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1, 2, 3]), frameHash: 42, shareEpoch: epoch)
        store.latestScreenText = [ScreenOCRLine(text: "旧屏幕文字", box: ScreenNormRect(x: 0, y: 0, width: 0.2, height: 0.1))]

        // 停止共享：立刻清空缓存并使旧 epoch 失效
        store.stopScreenShareSession()
        // 模拟停止后迟到的采集帧回调 -> 必须被丢弃
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([9, 9, 9]), frameHash: 99, shareEpoch: epoch)
        // 等待在途 OCR 完成 -> 也必须被丢弃，不能回灌旧文字
        try await Task.sleep(for: .milliseconds(90))

        await store.submitUserPrompt("Summarize")
        let input = await planner.lastInput
        #expect(input?.screenJPEG == nil)
        #expect(input?.screenLines.isEmpty == true)
        #expect(store.latestFrameJPEG == nil)
        #expect(store.latestFrameHash == 0)
        #expect(store.latestScreenText.isEmpty)
    }

    @Test("Review #2: 硬件模式未收到实时画面时严禁下发点击")
    @MainActor
    func review2HardwareNeedsActualFrame() async {
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-r2-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: RecordingRemotePlanner(label: "Settings")
        )
        store.mode = .hardware
        await store.submitUserPrompt("Settings")
        let receipts = await actuator.recordedReceipts()
        #expect(receipts.isEmpty)
        #expect(store.lastStepCapabilities.allowsInput == false)
    }

    @Test("Review #3: 硬件模式单步视觉门禁禁止同帧连点，新画面到达后才可重新规划继续")
    @MainActor
    func review3SecondHardwareStepRequiresFreshObservation() async {
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let planner = RecordingRemotePlanner(label: "Settings", stepCount: 2)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-r3-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: planner
        )
        store.mode = .hardware
        store.latestFrameJPEG = Data([1, 2, 3])
        store.latestFrameHash = 42

        await store.submitUserPrompt("Physical action fixture")
        #expect((await actuator.recordedReceipts()).count == 1)
        #expect(store.awaitingFreshObservation == true)

        // 画面未变化时尝试继续 -> 仍拒绝执行第 2 步
        await store.resumeHardwareAfterFreshObservation()
        #expect((await actuator.recordedReceipts()).count == 1)

        // 新画面到达后调用继续 -> 重新规划并执行下一步（依然受单步门禁限制）
        store.latestFrameJPEG = Data([7, 8, 9])
        store.latestFrameHash = 77
        await store.resumeHardwareAfterFreshObservation()
        #expect((await actuator.recordedReceipts()).count == 2)
        #expect(await planner.callCount == 2)
    }

    @Test("Review #4: 高危审批等待期间换页时拒绝执行旧坐标并基于新画面重新审批")
    @MainActor
    func review4ApprovalRequiresSameScreenAndReplansOnChange() async throws {
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let planner = RecordingRemotePlanner(label: "确认支付")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-r4-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: planner
        )
        store.mode = .hardware
        store.latestFrameJPEG = Data([1, 2, 3])
        store.latestFrameHash = 42

        await store.submitUserPrompt("Physical action fixture")
        let firstApproval = try #require(store.pendingApproval)

        // 等待确认期间页面发生变化
        store.latestFrameJPEG = Data([4, 5, 6])
        store.latestFrameHash = 24
        await store.resolveApproval(.allowOnce)

        // 绝不执行旧坐标，且触发了基于新画面的重新规划与新审批
        #expect((await actuator.recordedReceipts()).isEmpty)
        #expect(await planner.callCount == 2)
        let replannedApproval = try #require(store.pendingApproval)
        #expect(replannedApproval.id != firstApproval.id)

        // 在新画面保持不变的情况下确认新审批 -> 允许执行 1 次
        await store.resolveApproval(.allowOnce)
        #expect((await actuator.recordedReceipts()).count == 1)
    }

    @Test("Review #5: 硬件模式无 API Key 时离线演示模板绝不向物理执行器下发动作")
    @MainActor
    func review5HardwareNeverExecutesDemoFallback() async {
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-r5-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir)
        )
        store.mode = .hardware
        store.latestFrameJPEG = Data([1, 2, 3])
        store.latestFrameHash = 42

        await store.submitUserPrompt("帮我做一份购物清单")
        #expect((await actuator.recordedReceipts()).isEmpty)

        await store.submitUserPrompt("帮我点一杯少冰美式，到付款前停下")
        #expect((await actuator.recordedReceipts()).isEmpty)
    }

    @Test("Keychain 实测: KeychainSecretStore 真实系统钥匙串写入、读取、更新与删除闭环")
    func realKeychainSecretStoreRoundTrip() throws {
        let service = "cc.dot.ohmydive.unittest.\(UUID().uuidString)"
        let account = "test_api_key"
        let keychain = KeychainSecretStore(service: service)
        defer { try? keychain.deleteSecret(account: account) }

        #expect(keychain.loadSecret(account: account) == nil)
        try keychain.saveSecret("sk-unit-initial-1234", account: account)
        #expect(keychain.loadSecret(account: account) == "sk-unit-initial-1234")

        try keychain.saveSecret("sk-unit-updated-5678", account: account)
        #expect(keychain.loadSecret(account: account) == "sk-unit-updated-5678")

        try keychain.deleteSecret(account: account)
        #expect(keychain.loadSecret(account: account) == nil)
    }

    // MARK: - Review Round 2 Async Timing / TOCTOU Regression Suite

    private actor AsyncPauseGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        func pause() async {
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func isPaused() -> Bool { continuation != nil }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private struct GatedTimingPlanner: MobilePlanning {
        let gate: AsyncPauseGate?
        let stepCount: Int

        func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
            await gate?.pause()
            let steps = (0..<stepCount).map { idx in
                PlanStep(
                    title: "Step \(idx + 1)",
                    detail: "Timing step \(idx + 1)",
                    action: .tap(xNorm: 0.4, yNorm: 0.6, label: "Step \(idx + 1)"),
                    targetApp: "Fixture",
                    targetLabel: "Step \(idx + 1)"
                )
            }
            return MobilePlanOutput(planTitle: "Timing Plan", reply: "", steps: steps, source: .remoteLLM)
        }

        func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
    }

    private actor GatedTimingActuator: HardwareActuator {
        nonisolated let channelName = "gated-timing"
        let executeGate: AsyncPauseGate?
        let readinessGate: AsyncPauseGate?
        private(set) var actions: [HardwareAction] = []

        init(executeGate: AsyncPauseGate? = nil, readinessGate: AsyncPauseGate? = nil) {
            self.executeGate = executeGate
            self.readinessGate = readinessGate
        }

        var isConnected: Bool {
            get async {
                await readinessGate?.pause()
                return true
            }
        }

        func execute(_ action: HardwareAction) async throws -> ActionReceipt {
            actions.append(action)
            await executeGate?.pause()
            return ActionReceipt(action: action, channel: channelName, latencyMs: 1, accepted: true)
        }

        func emergencyStop() async {}
    }

    private func waitUntilPaused(_ gate: AsyncPauseGate) async -> Bool {
        for _ in 0..<100 {
            if await gate.isPaused() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("Timing #1: 模型规划期间换页，旧帧规划结果作废且不下发点击")
    @MainActor
    func timing1PlannerResultInvalidAfterScreenChanges() async {
        let gate = AsyncPauseGate()
        let actuator = GatedTimingActuator()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-t1-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: GatedTimingPlanner(gate: gate, stepCount: 1)
        )
        store.mode = .hardware
        store.latestFrameJPEG = Data([1])
        store.latestFrameHash = 1

        let task = Task { await store.submitUserPrompt("Timing #1") }
        #expect(await waitUntilPaused(gate))
        store.latestFrameJPEG = Data([2])
        store.latestFrameHash = 2
        await gate.release()
        await task.value

        #expect((await actuator.actions).isEmpty)
        #expect(store.awaitingFreshObservation == true)
    }

    @Test("Timing #2: 第一步等硬件回执期间到达新帧，绝不继续执行旧计划第二步")
    @MainActor
    func timing2FrameArrivesDuringFirstActionReceiptBlocksOldStep2() async {
        let gate = AsyncPauseGate()
        let actuator = GatedTimingActuator(executeGate: gate)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-t2-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: GatedTimingPlanner(gate: nil, stepCount: 2)
        )
        store.mode = .hardware
        store.latestFrameJPEG = Data([1])
        store.latestFrameHash = 1

        let task = Task { await store.submitUserPrompt("Timing #2") }
        #expect(await waitUntilPaused(gate))
        // 在第 1 步硬件回执尚未返回时，新屏幕帧已经到达
        store.latestFrameJPEG = Data([2])
        store.latestFrameHash = 2
        await gate.release()
        await task.value

        #expect((await actuator.actions).count == 1)
        #expect(store.awaitingFreshObservation == true)
    }

    @Test("Timing #3: 等待硬件就绪期间停止屏幕共享，返回后绝不下发点击")
    @MainActor
    func timing3StopSharingWhileHardwareReadinessPendingBlocksDispatch() async {
        let gate = AsyncPauseGate()
        let actuator = GatedTimingActuator(readinessGate: gate)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-t3-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: GatedTimingPlanner(gate: nil, stepCount: 1)
        )
        store.mode = .hardware
        store.startScreenShareSession()
        store.latestFrameJPEG = Data([1])
        store.latestFrameHash = 1

        let task = Task { await store.submitUserPrompt("Timing #3") }
        #expect(await waitUntilPaused(gate))
        store.stopScreenShareSession()
        await gate.release()
        await task.value

        #expect((await actuator.actions).isEmpty)
        #expect(store.hasLiveScreenFrame == false)
    }

    // MARK: - Review Round 3 Capture Provenance & Frame-Bound OCR Regression Suite

    private struct EmptyOCRRecognizer: ScreenTextRecognizing {
        func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] { [] }
    }

    @Test("Provenance #1: 切换屏幕共享源后首帧到达前立即清空旧画面并禁止硬件点击")
    @MainActor
    func provenance1ChangingCaptureSourceClearsPriorFrame() async {
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let planner = RecordingRemotePlanner(label: "Fixture")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-p1-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: planner,
            textRecognizer: EmptyOCRRecognizer()
        )
        store.mode = .hardware

        let firstEpoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1]), frameHash: 1, shareEpoch: firstEpoch)
        #expect(store.hasLiveScreenFrame == true)

        // 切换共享源开启新代次，尚未收到新帧
        _ = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        // 旧代次迟到帧也必须被丢弃
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([9]), frameHash: 9, shareEpoch: firstEpoch)

        await store.submitUserPrompt("Start after replacing capture source")
        let input = await planner.lastInput
        #expect(input?.screenJPEG == nil)
        #expect(input?.screenLines.isEmpty == true)
        #expect((await actuator.recordedReceipts()).isEmpty)
    }

    @Test("Provenance #2: 换帧后旧页 OCR 立即失效，绝不与新截图混发给规划器")
    @MainActor
    func provenance2FrameChangeInvalidatesPriorOCR() async {
        let planner = RecordingRemotePlanner(label: "Read")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-p2-\(UUID().uuidString)")
        let store = DiveSessionStore(
            bridge: AppGroupBridge(directory: dir),
            planner: planner,
            textRecognizer: EmptyOCRRecognizer()
        )
        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1]), frameHash: 1, shareEpoch: epoch)
        store.updateScreenOCR([ScreenOCRLine(text: "previous page", box: ScreenNormRect(x: 0, y: 0, width: 0.2, height: 0.1))])
        #expect(store.activeFrameScreenText.map(\.text) == ["previous page"])

        // 到达第 2 帧 -> 旧页 OCR 立即作废
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([2]), frameHash: 2, shareEpoch: epoch)
        await store.submitUserPrompt("Read new page")

        let input = await planner.lastInput
        #expect(input?.screenJPEG == Data([2]))
        #expect(input?.screenLines.isEmpty == true)
        #expect(store.latestScreenText.isEmpty)
    }

    @Test("Real-device fix: 隐私弹窗延迟拉起屏幕共享选择器，等待 Sheet 退场 onDismiss 后仅触发一次")
    @MainActor
    func deferredScreenShareAfterPrivacySheetDismissal() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-defer-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))
        var startCalls = 0
        store.onRequestNativeScreenShareStart = {
            startCalls += 1
        }

        // 首次点击开启 -> 弹出隐私说明 Sheet，不直接拉系统选择器
        #expect(store.requestStartScreenShare() == false)
        #expect(store.showPrivacyConsentSheet == true)
        #expect(startCalls == 0)

        // 用户点同意并开启看屏（延迟拉起）-> 先关 Sheet，不立即同步撞退场动画
        store.acceptPrivacyConsentAndStartShare(deferNativeStart: true)
        #expect(store.hasAcceptedScreenPrivacyConsent == true)
        #expect(store.showPrivacyConsentSheet == false)
        #expect(store.pendingNativeScreenShareAfterConsent == true)
        #expect(startCalls == 0)

        // Sheet onDismiss 回调到达 -> 触发且仅触发一次系统选择器
        store.consumePendingScreenShareAfterConsent()
        #expect(store.pendingNativeScreenShareAfterConsent == false)
        #expect(startCalls == 1)
        store.consumePendingScreenShareAfterConsent()
        #expect(startCalls == 1)
    }

    @Test("Real-device fix: 蓝牙断连后重连就绪自动清除过期的断连提示条")
    @MainActor
    func bleReconnectClearsStaleDisconnectBanner() async throws {
        actor ReconnectMockTransport: ESP32ByteTransport {
            nonisolated let channelName: String = "ble-gatt-sim"
            var isLinkConnected: Bool = true
            var maxWriteChunkBytes: Int = 180
            weak var actuator: ESP32TransportActuator?
            func bind(_ actuator: ESP32TransportActuator) { self.actuator = actuator }
            func writeChunk(_ data: Data) async throws {
                let text = String(decoding: data, as: UTF8.self)
                if text.contains("\"t\":\"status\""), let actuator {
                    let reply = "{\"t\":\"status\",\"product\":\"OhMyDive-Click\",\"hw\":\"M5StopWatch\",\"ble_connected\":true,\"ble_encrypted\":true,\"hid_ready\":true,\"sub_touch\":true,\"sub_kbd\":true,\"sub_consumer\":true,\"sub_mouse\":true,\"gatt_sub\":true,\"emergency_stopped\":false,\"wifi\":false,\"battery\":97,\"actions\":1,\"heap\":100000}\n"
                    await actuator.handleIncomingBytes(Data(reply.utf8))
                }
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ble-banner-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir))
        let transport = ReconnectMockTransport()
        let esp32 = ESP32TransportActuator(transport: transport)
        await transport.bind(esp32)
        await store.attachESP32Actuator(esp32)

        // 先模拟一次断连 -> 显示过期断连横幅
        await esp32.handleDisconnect()
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.statusBanner?.contains("蓝牙连接已断开") == true)

        // 重新连上并握手成功 -> 自动刷新为已重连待校准提示，不再残留「已断开」
        _ = try await esp32.handleConnectedAndSubscribed()
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.blePhase == .connected)
        #expect(store.statusBanner?.contains("蓝牙连接已断开") == false)
        #expect(store.statusBanner?.contains("已重新连接") == true)
    }

    @Test("Real-device fix: 连续快帧到达时单飞合并 OCR 不饥饿且绝不回灌旧帧文字")
    @MainActor
    func coalescingOCRCompletesLatestFrameWithoutStarvation() async throws {
        final class CountingSlowOCR: ScreenTextRecognizing, @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0
            func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] {
                let n: Int = {
                    lock.lock()
                    defer { lock.unlock() }
                    callCount += 1
                    return callCount
                }()
                try? await Task.sleep(for: .milliseconds(40))
                let tag = jpegData.first ?? 0
                return [ScreenOCRLine(text: "Frame-\(tag)-Call-\(n)", box: ScreenNormRect(x: 0.4, y: 0.4, width: 0.2, height: 0.05))]
            }
        }

        let ocr = CountingSlowOCR()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ocr-coalesce-\(UUID().uuidString)")
        let store = DiveSessionStore(bridge: AppGroupBridge(directory: dir), textRecognizer: ocr)
        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()

        // 连续快速推入 3 帧（间隔远小于 OCR 耗时 40ms）
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1]), frameHash: 1, shareEpoch: epoch)
        try await Task.sleep(for: .milliseconds(10))
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([2]), frameHash: 2, shareEpoch: epoch)
        try await Task.sleep(for: .milliseconds(10))
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([3]), frameHash: 3, shareEpoch: epoch)

        // 等待两轮单飞合并完成（第 1 帧完成后直接识别最新第 3 帧，跳过中间已过期的第 2 帧）
        try await Task.sleep(for: .milliseconds(160))
        #expect(ocr.callCount == 2)
        #expect(store.latestScreenText.first?.text == "Frame-3-Call-2")
        #expect(store.activeFrameScreenText.first?.text == "Frame-3-Call-2")
    }

    @Test("DeepSeek Flash 升级迁移: 旧版 v1 deepseek-chat 配置自动升级为 deepseek-flash 并开启截图，且尊重后续手动修改")
    @MainActor
    func legacyV1DeepSeekChatMigratesToDeepSeekFlash() throws {
        let suiteName = "cc.dot.ohmydive.migrate.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        // 模拟旧版 App 已写入的 v1 JSON（无 schemaVersion，model=deepseek-chat，sendScreenImage=false）
        let legacyJSON = """
        {
          "hasAcceptedScreenPrivacyConsent": true,
          "cloudConfig": {
            "endpoint": "https://ohmydive.dot.cc",
            "mqttHost": "ohmydive.dot.cc",
            "mqttPort": 8883,
            "useTLS": true,
            "uploadFramesToCloud": false
          },
          "aiConfig": {
            "baseURL": "https://api.deepseek.com/v1",
            "model": "deepseek-chat",
            "sendScreenImage": false,
            "enabled": true
          },
          "safetyLevel": "high_risk_only",
          "textInputStrategy": "hid_unicode",
          "touchMode": "digitizer_0x0d",
          "darkThemePreferred": true,
          "customSkills": []
        }
        """
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(Data(legacyJSON.utf8), forKey: UserDefaultsPreferencesStore.storageKey)

        let prefsStore = UserDefaultsPreferencesStore(suiteName: suiteName)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-mig-\(UUID().uuidString)")
        let upgraded = DiveSessionStore(bridge: AppGroupBridge(directory: dir), preferencesStore: prefsStore)
        #expect(upgraded.aiConfig.model == "deepseek-flash")
        #expect(upgraded.aiConfig.sendScreenImage == true)
        #expect(prefsStore.load()?.schemaVersion == PersistedAppPreferences.currentSchemaVersion)

        // 升级完成后，若用户主动改回其它模型或关闭视觉截图，下次启动必须尊重用户选择
        upgraded.aiConfig.model = "deepseek-chat"
        upgraded.aiConfig.sendScreenImage = false
        let relaunched = DiveSessionStore(bridge: AppGroupBridge(directory: dir), preferencesStore: prefsStore)
        #expect(relaunched.aiConfig.model == "deepseek-chat")
        #expect(relaunched.aiConfig.sendScreenImage == false)
    }

    @Test("Real-device fix: 规划期间同一帧端侧 OCR 补齐不误判为换页")
    @MainActor
    func sameFrameLateOCRDoesNotInvalidateHardwarePlan() async {
        let gate = AsyncPauseGate()
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-lateocr-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: GatedTimingPlanner(gate: gate, stepCount: 1)
        )
        store.mode = .hardware
        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1, 2, 3]), frameHash: 42, shareEpoch: epoch)
        let frameSeq = store.observationSequence

        let task = Task { await store.submitUserPrompt("Click target") }
        #expect(await waitUntilPaused(gate))
        // 规划器尚未返回时，同一帧的端侧 OCR 结果回填（画面本身未变）
        store.updateScreenOCR(
            [ScreenOCRLine(text: "伴侣", box: ScreenNormRect(x: 0.7, y: 0.9, width: 0.2, height: 0.05))],
            forObservationSequence: frameSeq
        )
        await gate.release()
        await task.value

        #expect((await actuator.recordedReceipts()).count == 1)
    }

    @Test("Cross-app auto-loop: 自动多步看屏循环、中文剪贴板粘贴+回车与拼音兜底")
    @MainActor
    func autoContinueHardwareLoopAndChineseInput() async throws {
        actor TwoStepCrossAppPlanner: MobilePlanning {
            var seenHistoryCounts: [Int] = []
            func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
                seenHistoryCounts.append(input.executedActions.count)
                if input.executedActions.isEmpty {
                    return MobilePlanOutput(
                        planTitle: "搜索复仇者联盟",
                        reply: "正在输入搜索词",
                        steps: [
                            PlanStep(
                                title: "输入复仇者联盟并回车",
                                detail: "在搜索框输入电影名",
                                action: .typeText(text: "复仇者联盟\n", strategy: .hidUnicode),
                                targetApp: "大众点评"
                            )
                        ],
                        source: .remoteLLM,
                        modelUsed: "deepseek-flash",
                        isDone: false
                    )
                }
                return MobilePlanOutput(
                    planTitle: "搜索复仇者联盟",
                    reply: "已查到复仇者联盟最新影评",
                    steps: [
                        PlanStep(title: "查看影评完成", detail: "已展示影评列表", action: nil, targetApp: "大众点评")
                    ],
                    source: .remoteLLM,
                    modelUsed: "deepseek-flash",
                    isDone: true
                )
            }
            func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
        }

        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let planner = TwoStepCrossAppPlanner()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-autoloop-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: actuator,
            bridge: AppGroupBridge(directory: dir),
            planner: planner,
            textRecognizer: EmptyOCRRecognizer()
        )
        store.mode = .hardware
        store.autoContinueHardwareLoop = true

        var pastedTexts: [String] = []
        store.onPreparePasteboardText = { text in
            pastedTexts.append(text)
            return true
        }

        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([1, 2]), frameHash: 11, shareEpoch: epoch)

        // 模拟 Step 1 执行后 120ms 到达新屏幕帧，触发自动推进第 2 轮规划并收口
        let frameFeeder = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            store.recordCapturedFrame(sent: true, width: 540, height: 1170, jpegData: Data([3, 4]), frameHash: 22, shareEpoch: epoch)
        }
        await store.submitUserPrompt("在大众点评看复仇者联盟影评")
        await frameFeeder.value

        #expect(pastedTexts == ["复仇者联盟"])
        let receipts = await actuator.recordedReceipts()
        // 中文通过 Cmd+V 粘贴 + Enter 提交，共 2 条底层 HID 快捷键动作
        #expect(receipts.count == 2)
        if case let .hotkey(keys) = receipts[0].action {
            #expect(keys == ["cmd", "v"])
        } else {
            Issue.record("Expected Cmd+V paste hotkey for Chinese text")
        }
        if case let .hotkey(keys) = receipts[1].action {
            #expect(keys == ["enter"])
        } else {
            Issue.record("Expected Enter hotkey after submit=true")
        }
        #expect(await planner.seenHistoryCounts == [0, 1])
        #expect(store.activePlan?.isFinished == true)
        #expect(store.messages.last?.text.contains("复仇者联盟") == true)
        #expect(DiveSessionStore.transliterateToASCIIPinyin("复仇者联盟") == "fuchouzhelianmeng")
        let speed = try #require(store.lastSpeedSummary)
        #expect(speed.stepsExecuted == 1)
        #expect(speed.samples.count == 2)
        #expect(speed.totalWallMs >= 1)
    }

    @Test("Real-device fix: SafetyGuard 英文词边界不误杀 dianping/shopping，且全面屏 Home 自动转底部上滑")
    @MainActor
    func safetyGuardWordBoundaryAndSwipeHomeTranslation() async {
        let guardEngine = SafetyGuard(level: .highRiskOnly)
        // "dianping" 包含 "pin"、"shopping" 包含 "pin"、"poster" 包含 "post"，均不应误报高危
        #expect(guardEngine.evaluate(action: .typeText(text: "dianping"), targetLabel: nil, screenContext: "搜索大众点评", appName: "Spotlight") == nil)
        #expect(guardEngine.evaluate(action: .tap(xNorm: 0.5, yNorm: 0.5, label: "shopping"), targetLabel: "shopping", screenContext: "逛商城", appName: "App") == nil)
        #expect(guardEngine.evaluate(action: .tap(xNorm: 0.5, yNorm: 0.5, label: "poster"), targetLabel: "poster", screenContext: "电影海报", appName: "大众点评") == nil)
        // 真正的 PIN / OTP / 支付仍必须精准拦截
        #expect(guardEngine.evaluate(action: .typeText(text: "1234"), targetLabel: "Enter PIN", screenContext: "SIM PIN", appName: "设置")?.category == .credential)
        #expect(guardEngine.evaluate(action: .tap(xNorm: 0.5, yNorm: 0.9, label: "确认支付 ¥38.00"), targetLabel: "确认支付 ¥38.00", screenContext: "订单页", appName: "美团")?.category == .payment)

        // 开启 useSwipeGestureForHome 时，硬件模式执行 .home 自动下发全面屏底部上滑手势
        struct HomePlanner: MobilePlanning {
            func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
                MobilePlanOutput(
                    planTitle: "回主屏",
                    reply: "已回主屏",
                    steps: [PlanStep(title: "回主屏", detail: "退出当前应用", action: .home, targetApp: "SpringBoard")],
                    source: .remoteLLM,
                    isDone: true
                )
            }
            func testConnection(config: AIConfig, apiKey: String) async throws -> String { "OK" }
        }
        let actuator = MockHardwareActuator(connected: true, simulatedLatencyMs: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-swipehome-\(UUID().uuidString)")
        let store = DiveSessionStore(actuator: actuator, bridge: AppGroupBridge(directory: dir), planner: HomePlanner())
        store.mode = .hardware
        store.useSwipeGestureForHome = true
        store.latestFrameJPEG = Data([1, 2, 3])
        store.latestFrameHash = 77
        await store.submitUserPrompt("回主屏")

        let receipts = await actuator.recordedReceipts()
        #expect(receipts.count == 1)
        if case let .swipe(fx, fy, tx, ty, _) = receipts[0].action {
            #expect(abs(fx - 0.5) < 0.01)
            #expect(fy > 0.95)
            #expect(abs(tx - 0.5) < 0.01)
            #expect(ty < 0.55)
        } else {
            Issue.record("Expected bottom-edge swipe gesture for Face ID Home")
        }
    }

    @Test("Mac-aligned Plain-Text DSL + SSE Streaming + KV-Cache Thread + Exact-URL HEAD Warmup")
    @MainActor
    func macAlignedPlainTextDSLSSEAndKVCacheThread() async throws {
        // 1) 验证对齐 Mac PhonePrompt 的 2 行纯文本协议（OCR #n 锚点 + 坐标 + swipe + handover + done）
        let ocr = [
            ScreenOCRLine(text: "美食", box: ScreenNormRect(x: 0.25, y: 0.25, width: 0.10, height: 0.04)),
            ScreenOCRLine(text: "确认支付 ¥38.00", box: ScreenNormRect(x: 0.60, y: 0.88, width: 0.30, height: 0.05))
        ]
        let tapOut = try MobileFastDSL.parse(
            "think 点美食分类\ntap #1",
            mode: .hardware,
            screenLines: ocr,
            textInputStrategy: .hidUnicode,
            modelUsed: "deepseek-flash",
            latencyMs: 280,
            ttfaMs: 240,
            promptTokens: 900,
            completionTokens: 9,
            cachedPromptTokens: 720
        )
        #expect(tapOut.isDone == false)
        #expect(tapOut.planTitle == "点美食分类")
        #expect(tapOut.completionTokens == 9)
        #expect(tapOut.cachedPromptTokens == 720)
        #expect(tapOut.steps.first?.targetLabel == "美食")
        if case let .tap(x, y, label) = tapOut.steps.first?.action {
            #expect(abs(x - 0.30) < 0.01)
            #expect(abs(y - 0.27) < 0.01)
            #expect(label == "美食")
        } else {
            Issue.record("Expected tap resolved from OCR #1")
        }

        // 高危按钮通过 #2 锚点解析后，仍保留完整 targetLabel 供 SafetyGuard 拦截
        let payOut = try MobileFastDSL.parse(
            "think 点确认支付\ntap #2",
            mode: .hardware,
            screenLines: ocr,
            textInputStrategy: .hidUnicode
        )
        #expect(payOut.steps.first?.targetLabel == "确认支付 ¥38.00")
        let guardReq = SafetyGuard(level: .highRiskOnly).evaluate(
            action: try #require(payOut.steps.first?.action),
            targetLabel: payOut.steps.first?.targetLabel,
            screenContext: "",
            appName: "美团"
        )
        #expect(guardReq?.category == .payment)

        // 2) 验证 SSE 流式增量解析（含 stream:true、stream_options、prompt_cache_hit_tokens、无 response_format）
        let http = MockHTTPTransport()
        let sseBody = """
        data: {"model":"deepseek-flash","choices":[{"delta":{"content":"think 回主屏\\n"}}]}

        data: {"model":"deepseek-flash","choices":[{"delta":{"content":"home\\n"}}]}

        data: {"model":"deepseek-flash","choices":[],"usage":{"prompt_tokens":1180,"completion_tokens":7,"prompt_cache_hit_tokens":960}}

        data: [DONE]
        """
        await http.configure(statusCode: 200, jsonString: sseBody)
        let planner = HybridMobilePlanner(http: http)
        var thread = MobileContextThread(keepScreenshots: 2)
        thread.reset(goal: "打开美团")
        for i in 1...4 {
            thread.appendObservation(step: i, note: nil, ocrPrompt: "#1 \"美团\" (300,270)", jpeg: Data([UInt8(i), 0xD8]))
            thread.appendAssistant("think 回主屏\nhome")
        }
        // 滞回裁剪后活跃截图不超过 keepScreenshots (2)
        let activeImages = thread.entries.filter { $0.jpeg != nil && !$0.imageDropped }.count
        #expect(activeImages == 2)

        let input = MobilePlanInput(
            goal: "打开美团",
            mode: .hardware,
            screenLines: ocr,
            screenJPEG: Data([0xFF, 0xD8]),
            recentMessages: [],
            textInputStrategy: .hidUnicode,
            aiConfig: AIConfig(),
            apiKey: "sk-test-123",
            cloudHost: "ohmydive.dot.cc"
        )
        let streamedOut = await planner.planFastStreamed(input, thread: thread)
        #expect(streamedOut.source == .remoteLLM)
        #expect(streamedOut.modelUsed == "deepseek-flash")
        #expect(streamedOut.planTitle == "回主屏")
        #expect(streamedOut.completionTokens == 7)
        #expect(streamedOut.cachedPromptTokens == 960)
        #expect(streamedOut.steps.first?.action == .home)

        let req = try #require(await http.capturedRequests.first)
        let reqObj = try #require(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
        #expect(reqObj["stream"] as? Bool == true)
        #expect((reqObj["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect(reqObj["response_format"] == nil)

        // 3) 验证 prewarm 直接对实际 chat/completions 路径发 HEAD（对齐 Mac PlannerTransport）
        await planner.prewarm(config: AIConfig(), force: true)
        let headReq = try #require(await http.capturedRequests.last)
        #expect(headReq.httpMethod == "HEAD")
        #expect(headReq.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
    }

    @Test("Real-device fix: 自动循环按需单次 OCR 防 ocrLines=0，且换页重规划永不丢弃截图")
    @MainActor
    func autoLoopOnDemandOCRAndReplanNeverDropsScreenshot() async throws {
        final class CountingOCR: ScreenTextRecognizing, @unchecked Sendable {
            private let lock = NSLock()
            private var _calls = 0
            var calls: Int { lock.withLock { _calls } }
            func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] {
                lock.withLock { _calls += 1 }
                return [
                    ScreenOCRLine(text: "6", box: ScreenNormRect(x: 0.60, y: 0.66, width: 0.12, height: 0.08))
                ]
            }
        }

        final class SequenceStreamHTTP: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var bodies: [Data] = []
            var capturedBodies: [Data] { lock.withLock { bodies } }
            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
            func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
                let body = request.httpBody ?? Data()
                lock.withLock { bodies.append(body) }
                let sse = """
                data: {"model":"deepseek-flash","choices":[{"delta":{"content":"think 读到数字6\\ndone \\"已识别到按键6\\"\\n"}}]}

                data: {"model":"deepseek-flash","choices":[],"usage":{"prompt_tokens":900,"completion_tokens":12,"prompt_cache_hit_tokens":384}}

                data: [DONE]
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let stream = AsyncThrowingStream<String, Error> { c in
                    for l in sse.components(separatedBy: .newlines) { c.yield(l) }
                    c.finish()
                }
                return (stream, resp)
            }
        }

        let ocr = CountingOCR()
        let http = SequenceStreamHTTP()
        let secrets = InMemorySecretStore()
        try secrets.saveSecret("sk-test-ondemand", account: DiveSessionStore.apiKeySecretAccount)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-ondemand-\(UUID().uuidString)")
        let store = DiveSessionStore(
            actuator: MockHardwareActuator(connected: true, simulatedLatencyMs: 0),
            bridge: AppGroupBridge(directory: dir),
            secretStore: secrets,
            planner: HybridMobilePlanner(http: http),
            textRecognizer: ocr
        )
        store.mode = .hardware
        store.autoContinueHardwareLoop = true
        let epoch = store.beginScreenShareEpoch()
        store.startScreenShareSession()
        // 先注入一帧但模拟刚到达尚未完成 OCR 的状态
        store.latestFrameJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        store.latestFrameHash = 888
        store.latestScreenText = []

        await store.submitUserPrompt("按 6")
        #expect(ocr.calls >= 1)
        let sentBody = try #require(http.capturedBodies.first)
        let sentText = String(data: sentBody, encoding: .utf8) ?? ""
        #expect(sentText.contains("#1 \\\"6\\\"") || sentText.contains("#1 \"6\""))
        #expect(sentText.contains("data:image/jpeg;base64,"))
        #expect(epoch > 0)
    }
}
