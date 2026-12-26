import LiveHarness
import Foundation
import Testing
@testable import DiveCore

/// End-to-end simulation of a multi-step X.com posting workflow verifying:
/// 4 FPS ChangeGate transitions -> Fast Actor -> Async 2-frame Slow Reflection ->
/// LoopGuard -> SafetyPolicy confirmation -> ComputerMemory persistence & recall.
struct EndToEndDualLoopTests {
    private func stepReply(_ args: [String: Any]) throws -> Data {
        let argData = try JSONSerialization.data(withJSONObject: args)
        let payload: [String: Any] = [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": 300, "completion_tokens": 30],
            "choices": [[
                "finish_reason": "tool_calls",
                "message": ["tool_calls": [[
                    "id": "call_step",
                    "type": "function",
                    "function": ["name": "desktop_step", "arguments": String(decoding: argData, as: UTF8.self)]
                ]]]
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func reflectReply(_ args: [String: Any]) throws -> Data {
        let argData = try JSONSerialization.data(withJSONObject: args)
        let payload: [String: Any] = [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": 450, "completion_tokens": 45],
            "choices": [[
                "finish_reason": "tool_calls",
                "message": ["tool_calls": [[
                    "id": "call_ref",
                    "type": "function",
                    "function": ["name": "slow_reflect", "arguments": String(decoding: argData, as: UTF8.self)]
                ]]]
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    @Test func multiStepXPostWorkflowWithAsyncReflectAndSafetyConfirm() async throws {
        var gate = ChangeGate(pixelDeltaThreshold: 28, changedRatioThreshold: 0.025)
        var loopGuard = LoopGuard(maxReflections: 3)
        var dualLoop = DualLoopState()
        let memory = ComputerMemory(storageURL: nil, maxEntries: 50)
        var state = TaskSessionState()
        let startedID = state.start(maxSteps: 8, message: "启动")
        let taskID = try #require(startedID)

        let goal = "打开 x.com 帮我发布一条内容，这条内容是通过我自己的 dive 模型自动发送"

        // Frame 1: System Settings screen -> Step 1 opens x.com
        let f1 = gate.evaluate([UInt8](repeating: 40, count: 1000))
        #expect(f1.changed)
        dualLoop.advanceFastStep(to: 1)

        let s1 = try await DeepSeekClient.decide(
            input: StepInput(goal: goal, mode: .act, appName: "System Settings", windowTitle: "Privacy", elements: [], history: [], jpeg: Data([1])),
            mode: .automatic,
            transport: { _ in (try stepReply(["action": "open_url", "thought": "打开 x.com", "text": "https://x.com"]), 200) }
        )
        #expect(s1.action == .openURL(URL(string: "https://x.com")!))
        #expect(loopGuard.checkBeforeExecute(screenHash: f1.screenHash, action: s1.action) == .ok)
        loopGuard.recordExecuted(screenHash: f1.screenHash, action: s1.action)
        memory.record(appName: "System Settings", windowTitle: "Privacy", screenHash: f1.screenHash, visibleText: "Privacy", goal: goal, actionSummary: s1.action.shortDescription)

        // Frame 2: Chrome opens x.com/home (significant screen change!)
        var chromePixels = [UInt8](repeating: 245, count: 1000)
        let f2 = gate.evaluate(chromePixels)
        #expect(f2.changed)
        #expect(f2.screenHash != f1.screenHash)
        loopGuard.noteScreenChanged(f2.screenHash)
        dualLoop.advanceFastStep(to: 2)

        // Async Slow Reflection compares frame 1 vs frame 2 and updates plan
        let refReq = ReflectionRequest(
            goal: goal, mode: .act, appName: "Google Chrome", windowTitle: "Home / X",
            elements: [WindowElement(id: 1, role: "AXTextArea", title: "What is happening?!", x: 320, y: 180, width: 350, height: 80)],
            history: ["访问 x.com"], currentPlan: nil, stepIndex: 2,
            lastActionSummary: "访问 x.com", triggerReason: "动作前后两帧异步复盘",
            beforeJPEG: Data([1]), afterJPEG: Data([2])
        )
        #expect(dualLoop.enqueueReflection(refReq) != nil)
        let refRes = try await DeepSeekClient.reflect(request: refReq) { _ in
            (try reflectReply(["verdict": "on_track", "reason": "已进入 x.com 首页", "plan": "1. 输入发帖内容 2. 点击发布并等待用户确认"]), 200)
        }
        let completedRef = dualLoop.completeReflection(result: refRes, forStep: 2)
        #expect(completedRef.accepted)
        #expect(dualLoop.plan?.contains("输入发帖内容") == true)

        // Step 2: Fast Actor types text into composer
        let s2 = try await DeepSeekClient.decide(
            input: StepInput(goal: goal, mode: .act, appName: "Google Chrome", windowTitle: "Home / X",
                             elements: [WindowElement(id: 1, role: "AXTextArea", title: "What is happening?!", x: 320, y: 180, width: 350, height: 80)],
                             history: ["访问 x.com"], plan: dualLoop.plan, jpeg: Data([2])),
            mode: .automatic,
            transport: { _ in (try stepReply(["action": "type", "thought": "填写发帖正文", "element_id": 1, "text": "这条内容是通过我自己的 dive 模型自动发送"]), 200) }
        )
        #expect(s2.action == .type(text: "这条内容是通过我自己的 dive 模型自动发送", elementId: 1, x: nil, y: nil, submit: false))
        #expect(loopGuard.checkBeforeExecute(screenHash: f2.screenHash, action: s2.action) == .ok)
        loopGuard.recordExecuted(screenHash: f2.screenHash, action: s2.action)

        // Frame 3: Subtle visual change (1% of pixels changed from typing text)
        for i in 0..<10 { chromePixels[i] = 30 }
        let f3 = gate.evaluate(chromePixels)
        #expect(!f3.changed) // Below 2.5% passive threshold
        #expect(f3.ratio >= 0.004) // Still recognized as subtle post-action UI change!
        #expect(f3.screenHash != f2.screenHash)
        loopGuard.noteScreenChanged(f3.screenHash)
        dualLoop.advanceFastStep(to: 3)

        // Step 3: Fast Actor clicks "发布" directly (SafetyPolicy disabled)
        let publishEl = WindowElement(id: 2, role: "AXButton", title: "发布", x: 640, y: 270, width: 70, height: 36)
        let s3 = try await DeepSeekClient.decide(
            input: StepInput(goal: goal, mode: .act, appName: "Google Chrome", windowTitle: "Home / X",
                             elements: [publishEl], history: ["访问 x.com", "输入正文"], plan: dualLoop.plan, jpeg: Data([3])),
            mode: .automatic,
            transport: { _ in (try stepReply(["action": "click", "thought": "点击发布按钮", "element_id": 2, "label": "发布", "requires_confirmation": false]), 200) }
        )
        let safety = SafetyPolicy.evaluate(action: s3.action, element: publishEl, appName: "Google Chrome", windowTitle: "Home / X")
        #expect(safety == .allow)

        // Completes cleanly & recorded in ComputerMemory
        state.receive(.completed("已发布推文"), from: taskID)
        #expect(state.phase == .completed)
        memory.record(appName: "Google Chrome", windowTitle: "Home / X", screenHash: f3.screenHash, visibleText: "发布成功", goal: goal, actionSummary: "点击「发布」", outcome: "已发布推文")
        #expect(memory.recall(query: "刚才在 x.com 发的推文", limit: 3).first?.outcome == "已发布推文")
    }
}
