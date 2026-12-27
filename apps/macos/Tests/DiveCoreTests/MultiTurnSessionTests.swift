import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct MultiTurnSessionTests {
    @Test func initialTurnAndFollowUpCarryPriorContext() {
        var session = MultiTurnSession()
        let t1 = session.beginTurn(goal: "打开计算器算 12 * 34", mode: .act, wasWorking: false)
        #expect(t1.generation == 1)
        #expect(t1.turn.kind == .initial)
        #expect(t1.priorContextForModel == nil)

        let finished = session.finishTurn(
            generation: t1.generation,
            status: .completed,
            outcome: "结果是 408",
            executedActions: ["打开计算器", "输入 12*34="]
        )
        #expect(finished == true)

        let t2 = session.beginTurn(goal: "再乘以 2", mode: .act, wasWorking: false)
        #expect(t2.generation == 2)
        #expect(t2.turn.kind == .followUp)
        #expect(t2.interruptedPreviousGoal == nil)
        let ctx = try? #require(t2.priorContextForModel)
        #expect(ctx?.contains("多轮连续对话上下文") == true)
        #expect(ctx?.contains("打开计算器算 12 * 34") == true)
        #expect(ctx?.contains("结果是 408") == true)
    }

    @Test func midTaskModificationSupersedesActiveRunAndBlocksStaleCallbacks() {
        var session = MultiTurnSession()
        let t1 = session.beginTurn(goal: "把桌面 5 张照片重命名成 trip-1 到 trip-5", mode: .act, wasWorking: false)
        #expect(t1.generation == 1)

        // User modifies task mid-run while Turn 1 is still active
        let t2 = session.beginTurn(
            goal: "算了改成 vacation-1 到 vacation-5",
            mode: .act,
            wasWorking: true,
            previousActions: ["打开访达 photos", "重命名第 1 张"],
            previousMessage: "正在执行第 2 步"
        )
        #expect(t2.generation == 2)
        #expect(t2.turn.kind == .steer)
        #expect(t2.interruptedPreviousGoal == "把桌面 5 张照片重命名成 trip-1 到 trip-5")
        #expect(session.turns.count == 2)
        #expect(session.turns[0].status == .superseded)
        #expect(session.turns[0].executedActions == ["打开访达 photos", "重命名第 1 张"])
        #expect(t2.priorContextForModel?.contains("用户已中途打断并修改了任务") == true)
        #expect(t2.priorContextForModel?.contains("重命名第 1 张") == true)

        // Stale completion callback from cancelled Turn 1 MUST be rejected
        let staleAccepted = session.finishTurn(
            generation: t1.generation,
            status: .interrupted,
            outcome: "旧任务被取消",
            executedActions: []
        )
        #expect(staleAccepted == false)
        #expect(session.turns[1].status == .running)

        // Turn 2 finishes cleanly
        let ok = session.finishTurn(
            generation: t2.generation,
            status: .completed,
            outcome: "已全部改为 vacation-1..5",
            executedActions: ["执行命令 mv"]
        )
        #expect(ok == true)
        #expect(session.turns[1].status == .completed)
    }

    @Test func manualStopBumpsGenerationAndResetClearsHistory() {
        var session = MultiTurnSession()
        let t1 = session.beginTurn(goal: "打开 Safari", mode: .act, wasWorking: false)
        let bumped = session.interruptCurrent(reason: "用户按 Esc 停止", executedActions: ["打开 Safari"])
        #expect(bumped > t1.generation)
        #expect(session.turns.last?.status == .interrupted)
        #expect(session.finishTurn(generation: t1.generation, status: .completed, outcome: "stale", executedActions: []) == false)

        session.reset()
        #expect(session.turns.isEmpty)
        #expect(!session.isMultiTurn)
    }

    @Test func contextThreadPreservesMultiTurnInstructionsAndStreamingPayload() throws {
        var thread = ContextThread(contextWindow: 128_000)
        thread.appendInstruction(StreamedPlanner.formatGoalInstruction(goal: "第一轮：打开 Pages", mode: .act))
        thread.appendAssistantText("open_app Pages")
        thread.appendInstruction(StreamedPlanner.formatGoalInstruction(
            goal: "第二轮：写一封给 Alex 的信",
            mode: .act,
            priorConversationContext: "【重要：用户已中途打断并修改了任务】上一轮已停止"
        ))
        let body = try StreamedPlanner.buildStreamPayload(projectedFrom: thread, allowRethink: false)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        let serialized = String(data: body, encoding: .utf8) ?? ""
        #expect(messages.count >= 3)
        #expect(serialized.contains("第一轮：打开 Pages"))
        #expect(serialized.contains("第二轮：写一封给 Alex 的信"))
        #expect(serialized.contains("用户已中途打断并修改了任务"))
    }
}
