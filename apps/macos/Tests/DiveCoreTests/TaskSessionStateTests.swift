import Foundation
import Testing
@testable import DiveCore

struct TaskSessionStateTests {
    @Test func staleEventsCannotMutateNewOrStoppedSession() throws {
        var state = TaskSessionState()
        let firstID = state.start(maxSteps: 10, message: "任务一")
        let first = try #require(firstID)
        #expect(state.start(maxSteps: 10) == nil)

        state.receive(.thinking(.fast, "快决策中"), from: first)
        #expect(state.phase == .thinkingFast)

        state.receive(.interrupted("用户接管"), from: first)
        #expect(state.phase == .interrupted)
        #expect(!state.isActive)

        // Late reply from cancelled first task must be ignored
        state.receive(.completed("迟到的完成"), from: first)
        #expect(state.phase == .interrupted)

        let secondID = state.start(maxSteps: 12, message: "任务二")
        let second = try #require(secondID)
        state.receive(.failed("旧任务报错"), from: first)
        #expect(state.activeID == second)
        #expect(state.phase == .observing)

        let req = ConfirmationRequest(action: .click(elementId: 1, x: 500, y: 500, label: "删除"), reason: "敏感删除", targetLabel: "点击「删除」")
        state.receive(.requestConfirmation(req), from: second)
        #expect(state.phase == .confirming)
        #expect(state.pendingConfirmation == req)

        state.receive(.resolvedConfirmation, from: second)
        #expect(state.pendingConfirmation == nil)

        state.receive(.completedStep(StepRecord(index: 1, summary: "完成", path: .fastRetry, latencyMs: 620), tokens: 500), from: second)
        state.receive(.completed("全部完成"), from: second)
        #expect(state.phase == .completed)
        #expect(state.totalTokens == 500)
        #expect(state.history.count == 1)
    }
}

extension TaskSessionStateTests {
    @Test func timingSummaryAccumulatesAndFormats() throws {
        var summary = TimingSummary()
        #expect(summary.summaryLine.isEmpty)
        summary.totalMs = 8400
        summary.steps = 3
        summary.waitMs = 1200
        summary.decideMs = 4500
        summary.executeMs = 2700
        #expect(summary.avgStepMs == 2800)
        #expect(summary.avgDecideMs == 1500)
        #expect(summary.summaryLine == "总 8.4s（等待 1.2s · 决策 4.5s · 执行 2.7s）")

        var state = TaskSessionState()
        let startedID = state.start()
        let id = try #require(startedID)
        #expect(state.maxSteps == 0)
        for i in 1...215 {
            state.receive(.completedStep(StepRecord(index: i, summary: "步骤 \(i)"), tokens: 1), from: id)
        }
        #expect(state.history.count == 200)
        #expect(state.history.first?.index == 16)
        state.receive(.timing(summary), from: id)
        #expect(state.timing == summary)
        state.receive(.interrupted("stop"), from: id)
        state.receive(.timing(TimingSummary()), from: id) // stale after stop is ignored
        #expect(state.timing == summary)
    }
}
