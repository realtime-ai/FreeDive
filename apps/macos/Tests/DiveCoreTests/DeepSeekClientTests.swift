import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct DeepSeekClientTests {
    private func makeResponse(tool: String, arguments: [String: Any], finish: String = "tool_calls", promptTokens: Int = 300, completionTokens: Int = 24) throws -> Data {
        let argData = try JSONSerialization.data(withJSONObject: arguments)
        let argString = String(decoding: argData, as: UTF8.self)
        let call: [String: Any] = [
            "id": "call_1",
            "type": "function",
            "function": ["name": tool, "arguments": argString]
        ]
        let payload: [String: Any] = [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": promptTokens, "completion_tokens": completionTokens],
            "choices": [["finish_reason": finish, "message": ["tool_calls": [call]]]]
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func sampleInput(mode: AgentMode = .act, reflectionHint: String? = nil) -> StepInput {
        StepInput(
            goal: "搜索 Swift 并发并打开第一条",
            mode: mode,
            appName: "Safari",
            windowTitle: "起始页",
            elements: [WindowElement(id: 1, role: "AXTextField", title: "地址和搜索栏", x: 300, y: 40, width: 400, height: 30)],
            history: [],
            plan: nil,
            reflectionHint: reflectionHint,
            jpeg: Data([0xFF, 0xD8, 0xFF])
        )
    }

    @Test func payloadAlwaysDisablesThinkingAcrossModes() throws {
        for mode: DecisionMode in [.automatic, .fast] {
            let data = try DeepSeekClient.buildPayload(input: sampleInput(reflectionHint: "画面未变化"), pass: mode)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
            #expect(json["reasoning_effort"] == nil)
            let tools = try #require(json["tools"] as? [[String: Any]])
            #expect(tools.count == 1)
            #expect(String(decoding: data, as: UTF8.self).contains("画面未变化"))
        }
    }

    @Test func malformedFastReplyRetriesOnceThenHandsBackToUser() async throws {
        let textOnly = try JSONSerialization.data(withJSONObject: [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": 120, "completion_tokens": 8],
            "choices": [["finish_reason": "stop", "message": ["content": "我需要再看看"]]]
        ])
        let finalStep = try makeResponse(tool: "desktop_step", arguments: [
            "action": "click",
            "thought": "点击搜索框",
            "element_id": 1
        ])
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            var passes: [DecisionPath] = []
            func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
            func record(_ p: DecisionPath) { lock.lock(); passes.append(p); lock.unlock() }
        }
        let counter = CallCounter()
        let decision = try await DeepSeekClient.decide(
            input: sampleInput(),
            mode: .automatic,
            beforeSend: { counter.record($0) },
            transport: { _ in
                (counter.next() == 1 ? textOnly : finalStep, 200)
            }
        )
        #expect(counter.calls == 2)
        #expect(counter.passes == [.fast, .fastRetry])
        #expect(decision.path == .fastRetry)
        #expect(decision.action == .click(elementId: 1, x: nil, y: nil, label: ""))

        // If BOTH attempts fail, throw immediately to hand back to user (no slow thinking escalation).
        let failCounter = CallCounter()
        await #expect(throws: Failure.self) {
            _ = try await DeepSeekClient.decide(
                input: sampleInput(),
                mode: .automatic,
                beforeSend: { failCounter.record($0) },
                transport: { _ in _ = failCounter.next(); return (textOnly, 200) }
            )
        }
        #expect(failCounter.calls == 2)
        #expect(failCounter.passes == [.fast, .fastRetry])
    }

    @Test func fastPassNeverEnablesThinking() throws {
        for pass in [DecisionMode.automatic, .fast] {
            let data = try DeepSeekClient.buildPayload(input: sampleInput(), pass: pass)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
            #expect(json["reasoning_effort"] == nil)
        }
    }

    @Test func forceRetryStaysOnFastNonThinkingPath() async throws {
        let retried = try makeResponse(tool: "desktop_step", arguments: [
            "action": "scroll",
            "thought": "目标在屏幕下方，先向下滚动",
            "direction": "down",
            "amount": 5
        ])
        final class PathBox: @unchecked Sendable {
            private let lock = NSLock()
            var paths: [DecisionPath] = []
            func append(_ p: DecisionPath) { lock.lock(); paths.append(p); lock.unlock() }
        }
        let box = PathBox()
        let decision = try await DeepSeekClient.decide(
            input: sampleInput(reflectionHint: "上一步无画面变化"),
            mode: .automatic,
            forceReflect: true,
            beforeSend: { box.append($0) },
            transport: { body in
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                #expect((json?["thinking"] as? [String: String])?["type"] == "disabled")
                return (retried, 200)
            }
        )
        #expect(box.paths == [.fastRetry])
        #expect(decision.path == .fastRetry)
        #expect(decision.action == .scroll(direction: .down, amount: 5, x: nil, y: nil))
    }

    @Test func rejectsMalformedOrOutOfBoundsActions() throws {
        let outOfBounds = try makeResponse(tool: "desktop_step", arguments: ["action": "click", "thought": "x", "x": 1500, "y": 500])
        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(outOfBounds, status: 200, path: .fast) }

        let missingTarget = try makeResponse(tool: "desktop_step", arguments: ["action": "click", "thought": "x"])
        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(missingTarget, status: 200, path: .fast) }

        let badURL = try makeResponse(tool: "desktop_step", arguments: ["action": "open_url", "thought": "x", "text": "file:///etc/passwd"])
        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(badURL, status: 200, path: .fast) }

        let badMod = try makeResponse(tool: "desktop_step", arguments: ["action": "hotkey", "thought": "x", "key": "c", "modifiers": ["super"]])
        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(badMod, status: 200, path: .fast) }

        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(Data(), status: 401, path: .fast) }
    }

    @Test func parsesFollowUpActionChunking() throws {
        let data = try makeResponse(tool: "desktop_step", arguments: [
            "action": "click",
            "thought": "聚焦并输入",
            "element_id": 1,
            "label": "输入框",
            "follow_up": [
                ["action": "type", "element_id": 1, "text": "my dive", "submit": true]
            ]
        ])
        let decision = try DeepSeekClient.parseStep(data, status: 200, path: .fast)
        #expect(decision.action == .click(elementId: 1, x: nil, y: nil, label: "输入框"))
        #expect(decision.followUpActions == [.type(text: "my dive", elementId: 1, x: nil, y: nil, submit: true)])
    }

    @Test func numberHintsAreScopedToTheMarkedScreenshot() throws {
        let base = sampleInput()
        let marked = StepInput(goal: base.goal, mode: base.mode, appName: base.appName,
                               windowTitle: base.windowTitle, elements: base.elements,
                               history: [], jpeg: base.jpeg, markedIDs: [1])
        for mode: DecisionMode in [.fast, .automatic] {
            let plain = try DeepSeekClient.buildPayload(input: base, pass: mode)
            let annotated = try DeepSeekClient.buildPayload(input: marked, pass: mode)
            #expect(!String(decoding: plain, as: UTF8.self).contains("红底白字编号"))
            #expect(String(decoding: annotated, as: UTF8.self).contains("红底白字编号（1）"))
        }
        #expect(AgentAction.click(elementId: 3, x: 100, y: 250, label: "").requestedElementID == 3)
        #expect(AgentAction.point(elementId: nil, x: 10, y: 20, instruction: "").requestedElementID == nil)
    }

    @Test func parsesDragAndDrawPathToolCalls() throws {
        let dragResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "drag",
            "thought": "画椭圆身体",
            "x": 380, "y": 440, "to_x": 620, "to_y": 560,
            "label": "马身"
        ])
        let dragDecision = try DeepSeekClient.parseStep(dragResp, status: 200, path: .fast)
        #expect(dragDecision.action == .drag(fromX: 380, fromY: 440, toX: 620, toY: 560, label: "马身"))

        let drawResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "draw_path",
            "thought": "画马背曲线",
            "points": [["x": 360, "y": 500], ["x": 480, "y": 420], ["x": 610, "y": 440]],
            "label": "马背"
        ])
        let drawDecision = try DeepSeekClient.parseStep(drawResp, status: 200, path: .fast)
        #expect(drawDecision.action == .drawPath(
            points: [NormalizedPoint(x: 360, y: 500), NormalizedPoint(x: 480, y: 420), NormalizedPoint(x: 610, y: 440)],
            label: "马背"
        ))

        let badDraw = try makeResponse(tool: "desktop_step", arguments: [
            "action": "draw_path",
            "thought": "点数不够",
            "points": [["x": 100, "y": 200]]
        ])
        #expect(throws: Failure.self) { try DeepSeekClient.parseStep(badDraw, status: 200, path: .fast) }
    }

    @Test func parsesP0ToolCalls() throws {
        let hoverResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "hover", "thought": "悬停展开菜单", "element_id": 4, "label": "更多"
        ])
        #expect(try DeepSeekClient.parseStep(hoverResp, status: 200, path: .fast).action == .hover(elementId: 4, x: nil, y: nil, label: "更多"))

        let scrollElResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "scroll", "thought": "滚动侧边栏", "direction": "down", "amount": 5, "element_id": 9, "label": "列表"
        ])
        #expect(try DeepSeekClient.parseStep(scrollElResp, status: 200, path: .fast).action == .scrollElement(direction: .down, amount: 5, elementId: 9, label: "列表"))

        let tripleResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "triple_click", "thought": "选中整行", "element_id": 2
        ])
        #expect(try DeepSeekClient.parseStep(tripleResp, status: 200, path: .fast).action == .tripleClick(elementId: 2, x: nil, y: nil, label: ""))

        let midResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "middle_click", "thought": "新标签打开", "x": 300, "y": 400
        ])
        #expect(try DeepSeekClient.parseStep(midResp, status: 200, path: .fast).action == .middleClick(elementId: nil, x: 300, y: 400, label: ""))

        let modResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "modifier_click", "thought": "后台打开链接", "modifiers": ["cmd"], "element_id": 6
        ])
        #expect(try DeepSeekClient.parseStep(modResp, status: 200, path: .fast).action == .modifierClick(modifiers: ["cmd"], elementId: 6, x: nil, y: nil, label: ""))

        let replaceResp = try makeResponse(tool: "desktop_step", arguments: [
            "action": "type", "thought": "清空重输", "element_id": 1, "text": "hello", "clear_before_typing": true, "submit": true
        ])
        #expect(try DeepSeekClient.parseStep(replaceResp, status: 200, path: .fast).action == .replace(text: "hello", elementId: 1, x: nil, y: nil, submit: true))
    }
}
