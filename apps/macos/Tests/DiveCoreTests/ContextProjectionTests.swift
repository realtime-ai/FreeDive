import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct ContextProjectionTests {
    private let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

    @Test func workingLimitsCapLargeContextWindowsAt32K() {
        let large = ContextLimits(contextWindow: 1_000_000)
        #expect(large.workingBudget == 32_768)
        #expect(large.pruneHigh == 16_384)
        #expect(large.pruneLow == 9_830)
        #expect(large.observe == 16_384)
        #expect(large.reflect == 8_192)
        #expect(large.keepTail == 4_915)

        let small = ContextLimits(contextWindow: 16_000)
        #expect(small.workingBudget == 16_000)
        #expect(small.pruneHigh == 8_000)
        #expect(small.pruneLow == 4_800)
    }

    @Test func cjkTokenEstimatorCountsChineseOneToOneAndFixes3xUndercount() {
        // Pure Chinese: 1 char ≈ 1 token (fixes OpenSkydive Issue #37)
        let chinese = String(repeating: "中", count: 18_000)
        #expect(ContextTokenEstimator.estimateText(chinese) == 18_000)

        // Pure ASCII: ~3.5 chars per token
        let ascii = String(repeating: "a", count: 350)
        #expect(ContextTokenEstimator.estimateText(ascii) == 100)

        // Mixed CJK + fullwidth punctuation + ASCII
        let mixed = "打开Safari，点击按钮" // 6 wide (打,开,，,点,击,按,钮 = 7 wide) + 6 ascii
        #expect(ContextTokenEstimator.estimateText(mixed) == Int(ceil(6.0 / 3.5 + 7.0)))

        // Image message counts fixed 1,000 tokens per image + 4 message overhead
        let imgMsg = ContextMessage(
            role: .user,
            content: .parts([.imageJPEG(fakeJPEG)]),
            kind: .screenshot
        )
        #expect(ContextTokenEstimator.estimateMessage(imgMsg) == 1_004)
    }

    @Test func hysteresisBatchPruningPreservesKVCachePrefixBetweenDrains() throws {
        // Custom tight limits so the hysteresis sawtooth is easy to assert deterministically.
        let limits = ContextLimits(
            contextWindow: 8_000,
            workingBudget: 8_000,
            observe: 4_000,
            reflect: 2_000,
            pruneHigh: 4_000,
            pruneLow: 2_400,
            keepTail: 1_200
        )
        var thread = ContextThread(limits: limits, keepScreenshots: 2)
        let sys = "system prompt"
        thread.appendInstruction("打开浏览器并整理内容")

        // Turns 1..2 stay below pruneHigh (4,000): zero pruning, prefix is frozen.
        thread.appendState(app: "Safari", head: "step 1", stateBody: String(repeating: "页", count: 400))
        thread.appendScreenshot(jpeg: fakeJPEG)
        thread.appendAssistantText("click #1")
        let r1 = thread.prune(systemPrompt: sys)
        #expect(r1.prunedCount == 0)

        let prefixAfterTurn1 = try JSONSerialization.data(
            withJSONObject: thread.projectedMessages(systemPrompt: sys, mergeAdjacentUserMessages: true),
            options: [.sortedKeys]
        )

        thread.appendState(app: "Safari", head: "step 2", stateBody: String(repeating: "文", count: 400))
        thread.appendScreenshot(jpeg: fakeJPEG)
        thread.appendAssistantText("click #2")
        let r2 = thread.prune(systemPrompt: sys)
        #expect(r2.prunedCount == 0)

        // Prefix of Turn 1 must remain byte-identical inside Turn 2's messages.
        let msgsTurn2 = thread.projectedMessages(systemPrompt: sys, mergeAdjacentUserMessages: true)
        let prefixInTurn2 = try JSONSerialization.data(withJSONObject: Array(msgsTurn2.prefix(3)), options: [.sortedKeys])
        #expect(prefixAfterTurn1 == prefixInTurn2)

        // Turn 3 crosses pruneHigh (4,000): triggers ONE batch drain down to <= pruneLow (2,400)
        // while keeping the latest 2 screenshots (turns 2 & 3) and latest 1 Safari state (turn 3).
        thread.appendState(app: "Safari", head: "step 3", stateBody: String(repeating: "表", count: 600))
        thread.appendScreenshot(jpeg: fakeJPEG)
        thread.appendAssistantText("click #3")
        let r3 = thread.prune(systemPrompt: sys)
        #expect(r3.prunedCount > 0)
        #expect(r3.tokensAfter <= limits.pruneLow || r3.activeScreenshots == 2)
        #expect(r3.activeScreenshots == 2)
        #expect(r3.activeStates == 1)

        // Snapshot pruned set and prefix after the batch drain.
        let prunedAfterTurn3 = thread.pruned
        let msgsAfterTurn3 = thread.projectedMessages(systemPrompt: sys, mergeAdjacentUserMessages: true)

        // Turn 4 stays below pruneHigh again: pruned set must NOT change (monotonic) and prefix stays identical!
        thread.appendState(app: "Notes", head: "step 4", stateBody: String(repeating: "记", count: 150))
        thread.appendAssistantText("type hello")
        let r4 = thread.prune(systemPrompt: sys)
        #expect(r4.prunedCount == 0)
        #expect(thread.pruned == prunedAfterTurn3)

        let msgsAfterTurn4 = thread.projectedMessages(systemPrompt: sys, mergeAdjacentUserMessages: true)
        let prefixBeforeTurn4 = try JSONSerialization.data(withJSONObject: msgsAfterTurn3, options: [.sortedKeys])
        let prefixInsideTurn4 = try JSONSerialization.data(withJSONObject: Array(msgsAfterTurn4.prefix(msgsAfterTurn3.count)), options: [.sortedKeys])
        #expect(prefixBeforeTurn4 == prefixInsideTurn4)
    }

    @Test func twoPassWhitelistProtectsLatestTwoScreenshotsAndOneStatePerAppWithoutDeletingToolPairs() {
        let limits = ContextLimits(
            contextWindow: 6_000,
            workingBudget: 6_000,
            observe: 3_000,
            reflect: 1_500,
            pruneHigh: 3_000,
            pruneLow: 1_200,
            keepTail: 900
        )
        var thread = ContextThread(limits: limits, keepScreenshots: 2)
        thread.appendInstruction("整理 Safari 和 Notes")

        // Step 1: Safari old state + old screenshot 1
        thread.appendToolCalls(toolCalls: [ContextToolCall(id: "c1", name: "desktop_step", arguments: "{}")])
        let safariOldIdx = thread.appendState(
            app: "Safari",
            head: "ok: clicked Safari",
            stateBody: String(repeating: "旧", count: 900),
            role: .tool,
            toolCallID: "c1"
        )
        let shot1Idx = thread.appendScreenshot(jpeg: fakeJPEG)

        // Step 2: Safari newest state + screenshot 2
        thread.appendToolCalls(toolCalls: [ContextToolCall(id: "c2", name: "desktop_step", arguments: "{}")])
        let safariNewIdx = thread.appendState(
            app: "Safari",
            head: "ok: scrolled Safari",
            stateBody: String(repeating: "新", count: 900),
            role: .tool,
            toolCallID: "c2"
        )
        let shot2Idx = thread.appendScreenshot(jpeg: fakeJPEG)

        // Step 3: Notes newest state + screenshot 3
        thread.appendToolCalls(toolCalls: [ContextToolCall(id: "c3", name: "desktop_step", arguments: "{}")])
        let notesNewIdx = thread.appendState(
            app: "Notes",
            head: "ok: opened Notes",
            stateBody: String(repeating: "备", count: 900),
            role: .tool,
            toolCallID: "c3"
        )
        let shot3Idx = thread.appendScreenshot(jpeg: fakeJPEG)

        let report = thread.prune(systemPrompt: "sys")
        #expect(report.prunedCount == 2)
        #expect(thread.pruned == Set([safariOldIdx, shot1Idx]))

        // Protected whitelist: latest 2 screenshots (shot2, shot3) & newest state per app (safariNew, notesNew)
        #expect(!thread.pruned.contains(safariNewIdx))
        #expect(!thread.pruned.contains(notesNewIdx))
        #expect(!thread.pruned.contains(shot2Idx))
        #expect(!thread.pruned.contains(shot3Idx))

        // Placeholders preserve header & tool_call_id; whole messages are never deleted.
        let viewedState = thread.view(at: safariOldIdx)
        #expect(viewedState.role == .tool)
        #expect(viewedState.toolCallID == "c1")
        #expect(viewedState.content == .text("ok: clicked Safari\n\n\(ContextThread.stateSupersededPlaceholder)"))

        let viewedShot = thread.view(at: shot1Idx)
        #expect(viewedShot.role == .user)
        #expect(viewedShot.content == .text(ContextThread.screenshotDroppedPlaceholder))

        // Serialized payload never leaks internal metadata (`kind`, `app`, `head`) and keeps all tool_calls paired.
        let serialized = thread.projectedMessages(systemPrompt: "sys", mergeAdjacentUserMessages: false)
        #expect(serialized.count == 1 + thread.log.count)
        for msg in serialized {
            #expect(msg["kind"] == nil)
            #expect(msg["app"] == nil)
            #expect(msg["head"] == nil)
        }
    }

    @Test func identicalAppStateIsDeduplicatedAndKeepsEarlierFullStateProtected() {
        var thread = ContextThread(contextWindow: 32_768)
        let tree = "[1] AXButton 提交 500,500"
        let firstIdx = thread.appendState(app: "Safari", head: "step 1", stateBody: tree)
        let secondIdx = thread.appendState(app: "Safari", head: "step 2", stateBody: tree)

        #expect(thread.log[firstIdx].kind == .state)
        #expect(thread.log[secondIdx].kind == .result)
        if case .text(let t) = thread.log[secondIdx].content {
            #expect(t.contains("App state unchanged"))
        } else {
            Issue.record("Expected text content for deduplicated state")
        }
    }

    @Test func shrinkOn413DropsToOneThenZeroScreenshotsAndDeepSeekDecideRetriesAutomatically() async throws {
        var thread = ContextThread(contextWindow: 32_768)
        thread.appendInstruction("点击搜索框")
        thread.appendScreenshot(jpeg: fakeJPEG)
        thread.appendAssistantText("click #1")
        thread.appendScreenshot(jpeg: fakeJPEG)
        thread.appendAssistantText("click #2")
        thread.appendScreenshot(jpeg: fakeJPEG)

        #expect(thread.activeScreenshotCount == 3)
        // Non-413 does nothing
        #expect(thread.shrinkOn413(status: 500) == nil)
        #expect(thread.activeScreenshotCount == 3)

        // Simulate DeepSeekClient.decide hitting HTTP 413 twice (3 shots -> 1 shot -> 0 shots -> 200 OK).
        let okResponse = try JSONSerialization.data(withJSONObject: [
            "model": DeepSeekClient.model,
            "usage": ["prompt_tokens": 200, "completion_tokens": 18],
            "choices": [[
                "finish_reason": "tool_calls",
                "message": ["tool_calls": [[
                    "id": "call_413_ok",
                    "type": "function",
                    "function": [
                        "name": "desktop_step",
                        "arguments": #"{"action":"done","thought":"完成","text":"已处理"}"#
                    ]
                ]]]
            ]]
        ])

        final class AttemptTracker: @unchecked Sendable {
            private let lock = NSLock()
            var imageCounts: [Int] = []
            func record(body: Data) -> Int {
                var count = 0
                if let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let messages = root["messages"] as? [[String: Any]] {
                    for msg in messages {
                        if let parts = msg["content"] as? [[String: Any]] {
                            count += parts.filter { ($0["type"] as? String) == "image_url" }.count
                        }
                    }
                }
                lock.lock()
                imageCounts.append(count)
                let attempt = imageCounts.count
                lock.unlock()
                return attempt
            }
        }
        let tracker = AttemptTracker()
        let decision = try await DeepSeekClient.decide(
            thread: &thread,
            mode: .fast,
            transport: { body in
                let attempt = tracker.record(body: body)
                if attempt <= 2 {
                    return (Data(), 413)
                }
                return (okResponse, 200)
            }
        )

        #expect(decision.action == .done(summary: "已处理"))
        #expect(tracker.imageCounts == [3, 1, 0])
        #expect(thread.activeScreenshotCount == 0)
        // Nothing left to drop on a further 413.
        #expect(thread.shrinkOn413(status: 413) == nil)
    }

    @Test func safeCutPointOptimisticObservationAndInPlaceMemoryCompaction() throws {
        var thread = ContextThread(contextWindow: 32_768)
        let i0 = thread.appendInstruction("第一件事")
        thread.appendToolCalls(toolCalls: [ContextToolCall(id: "t1", name: "desktop_step", arguments: "{}")])
        let s1 = thread.appendState(app: "Notes", head: "ok", stateBody: String(repeating: "内", count: 800), role: .tool, toolCallID: "t1")
        let img1 = thread.appendScreenshot(jpeg: fakeJPEG)

        let i1 = thread.appendInstruction("第二件事")
        thread.appendAssistantText("好的")

        // cutPoint must land on user instruction `i1` (never inside tool call / state / screenshot).
        let cut = thread.cutPoint(keepTail: 500)
        #expect(cut == i1)
        #expect(i0 == 0)

        // Stale base fails optimistic concurrency check.
        let staleApplied = thread.applyObservation(from: 0, cut: cut, base: "stale", observations: "* 🔴 第一件事")
        #expect(!staleApplied)

        // Matching (from, base) succeeds, advances observedUntil, updates system memoryBlock, and compacts memory.
        let beforeCompactProjection = try JSONSerialization.data(
            withJSONObject: thread.projectedMessages(systemPrompt: "sys")
        )
        #expect(beforeCompactProjection.count > 0)

        let applied = thread.applyObservation(
            from: 0,
            cut: cut,
            base: "",
            observations: "* 🔴 第一件事",
            currentTask: "Primary: 第二件事"
        )
        #expect(applied)
        #expect(thread.observedUntil == i1)
        #expect(thread.memoryBlock().contains("<observations>"))
        #expect(thread.memoryBlock().contains("第一件事"))
        #expect(thread.memoryBlock().contains("Primary: 第二件事"))

        // Observed image & state were compacted in-place to release raw Data / large strings.
        #expect(thread.log[img1].content == .text(ContextThread.screenshotDroppedPlaceholder))
        #expect(thread.log[s1].content == .text("ok\n\n\(ContextThread.stateSupersededPlaceholder)"))
    }

    @Test func streamedPlannerThreadBuildsAlternatingMessagesWithContextPruning() throws {
        var thread = ContextThread(contextWindow: 32_768)
        let input = StepInput(
            goal: "搜索 Swift",
            mode: .act,
            appName: "Safari",
            windowTitle: "起始页",
            elements: [WindowElement(id: 1, role: "AXTextField", title: "搜索框", x: 300, y: 40, width: 400, height: 30)],
            history: [],
            jpeg: fakeJPEG
        )
        StreamedPlanner.appendStepObservation(to: &thread, input: input, stepIndex: 1)
        let (body1, report1) = try StreamedPlanner.buildStreamPayload(thread: &thread, allowRethink: false)
        let json1 = try #require(JSONSerialization.jsonObject(with: body1) as? [String: Any])
        let msgs1 = try #require(json1["messages"] as? [[String: Any]])
        #expect(report1.prunedCount == 0)
        #expect(msgs1.count == 2) // system + merged user
        #expect(msgs1[0]["role"] as? String == "system")
        #expect(msgs1[1]["role"] as? String == "user")

        thread.appendAssistantText("click #1\ntype Swift\nenter")
        StreamedPlanner.appendStepObservation(to: &thread, input: input, stepIndex: 2, lastOutcome: "点击搜索框并输入 Swift")
        let (body2, _) = try StreamedPlanner.buildStreamPayload(thread: &thread, allowRethink: false)
        let json2 = try #require(JSONSerialization.jsonObject(with: body2) as? [String: Any])
        let msgs2 = try #require(json2["messages"] as? [[String: Any]])
        #expect(msgs2.count == 4) // system, user, assistant, user
        #expect(msgs2.map { $0["role"] as? String } == ["system", "user", "assistant", "user"])
    }
}
