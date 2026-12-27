import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct DualLoopCoordinatorTests {
    private func sampleRequest(step: Int, before: Data? = Data([1, 2]), after: Data = Data([3, 4])) -> ReflectionRequest {
        ReflectionRequest(
            goal: "在 Safari 中搜索 Swift 并打开第一条",
            mode: .act,
            appName: "Safari",
            windowTitle: "百度搜索",
            elements: [],
            history: ["点击地址栏"],
            currentPlan: nil,
            stepIndex: step,
            lastActionSummary: "点击搜索",
            triggerReason: "动作前后两帧异步复盘",
            beforeJPEG: before,
            afterJPEG: after
        )
    }

    @Test func coalescesOverlappingSlowRequestsAndDropsStale() {
        var state = DualLoopState()
        state.advanceFastStep(to: 1)

        // First request starts immediately
        let r1 = state.enqueueReflection(sampleRequest(step: 1))
        #expect(r1?.stepIndex == 1)
        #expect(state.isReflecting)

        // Two more arrive while step 1 is still in flight; only freshest (step 3) is retained
        #expect(state.enqueueReflection(sampleRequest(step: 2)) == nil)
        #expect(state.enqueueReflection(sampleRequest(step: 3)) == nil)

        // Fast loop advances to step 5 -> step 1 is now stale (lag = 4 > 2)
        state.advanceFastStep(to: 5)
        let staleResult = ReflectionResult(verdict: .onTrack, plan: "旧计划", hint: nil, reason: "旧结果", promptTokens: 10, completionTokens: 5, model: DeepSeekClient.model)
        let out1 = state.completeReflection(result: staleResult, forStep: 1)
        #expect(!out1.accepted)
        #expect(out1.nextQueued?.stepIndex == 3)
        #expect(state.plan == nil)

        // Step 3 completes while fast loop is at step 5 (lag = 2 <= 2) -> accepted!
        let freshResult = ReflectionResult(verdict: .correct, plan: "1. 点击第一条 2. 确认加载", hint: "点击正文区链接", reason: "上一步未命中", promptTokens: 20, completionTokens: 10, model: DeepSeekClient.model)
        let out2 = state.completeReflection(result: freshResult, forStep: 3)
        #expect(out2.accepted)
        #expect(out2.nextQueued == nil)
        #expect(state.plan == "1. 点击第一条 2. 确认加载")

        let directive = state.consumeDirective()
        #expect(directive?.verdict == .correct)
        #expect(directive?.hint == "点击正文区链接")
        #expect(state.consumeDirective() == nil)
    }

    @Test func asyncReflectPayloadIncludesTwoFramesAndMemory() async throws {
        let req = sampleRequest(step: 2, before: Data([0xAA, 0xBB]), after: Data([0xCC, 0xDD]))
        let body = try DeepSeekClient.buildReflectionPayload(request: req, memoryContext: "[21:30:00] Safari · Swift 文档")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
        #expect(json["reasoning_effort"] == nil)

        let messages = try #require(json["messages"] as? [[String: Any]])
        let parts = try #require(messages.last?["content"] as? [[String: Any]])
        let imageParts = parts.filter { ($0["type"] as? String) == "image_url" }
        #expect(imageParts.count == 2)
        for img in imageParts {
            let urlObj = try #require(img["image_url"] as? [String: Any])
            #expect(urlObj["detail"] as? String == "low")
        }

        let rawText = String(decoding: body, as: UTF8.self)
        #expect(rawText.contains("Swift 文档"))
        #expect(rawText.contains("动作前画面"))

        // Parse slow_reflect tool call response
        let argData = try JSONSerialization.data(withJSONObject: [
            "verdict": "done",
            "reason": "页面已打开目标文档",
            "plan": "任务完成"
        ])
        let replyPayload: [String: Any] = [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": 520, "completion_tokens": 48],
            "choices": [[
                "finish_reason": "tool_calls",
                "message": ["tool_calls": [[
                    "id": "call_r1",
                    "type": "function",
                    "function": ["name": "slow_reflect", "arguments": String(decoding: argData, as: UTF8.self)]
                ]]]
            ]]
        ]
        let replyData = try JSONSerialization.data(withJSONObject: replyPayload)
        let parsed = try await DeepSeekClient.reflect(request: req, transport: { _ in (replyData, 200) })
        #expect(parsed.verdict == .done)
        #expect(parsed.reason == "页面已打开目标文档")
        #expect(parsed.promptTokens == 520)
    }
}
