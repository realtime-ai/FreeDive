import Testing
import DiveCore
import LiveHarness

@Suite("Speculative Pre-Plan (Option A Single-Turn Safety & Promotion)")
struct SpeculativePrePlanTests {

    @Test("High-risk goals and sensitive actions are blocked from speculative pre-planning")
    func highRiskGoalsAndActionsBlocked() {
        #expect(SpeculativeRiskClassifier.isHighRiskGoal("给老板发微信说方案已定稿"))
        #expect(SpeculativeRiskClassifier.isHighRiskGoal("帮我把桌面的草稿删掉"))
        #expect(SpeculativeRiskClassifier.isHighRiskGoal("立即付款提交订单"))
        #expect(!SpeculativeRiskClassifier.isHighRiskGoal("帮我打开计算器算 12 乘 34"))

        var coordinator = SpeculativePrePlanCoordinator()
        let rejected = coordinator.begin(specID: "spec-1", goal: "给老板发微信说定了", mode: .act)
        #expect(rejected == .rejected(reason: "high_risk_goal"))
        #expect(coordinator.status == .idle)

        // Even if the goal looked benign, a sensitive LLM action (e.g. clicking "发送") cannot be promoted.
        let accepted = coordinator.begin(specID: "spec-2", goal: "帮我处理当前消息", mode: .act)
        guard case .accepted(let gen, _) = accepted else {
            Issue.record("Expected benign goal to be accepted")
            return
        }
        let riskySnap = SpeculativePrePlanSnapshot(
            specID: "spec-2",
            goal: "帮我处理当前消息",
            mode: .act,
            targetAppName: "WeChat",
            targetWindowTitle: "工作群",
            screenHash: 42,
            preparedAtMs: 1000,
            payload: .streamedLines(
                rawLines: ["click #5"],
                parsedActions: [.click(elementId: 5, x: nil, y: nil, label: "发送")],
                tokens: 120,
                latencyMs: 380
            )
        )
        let acceptedRisky = coordinator.markReady(generation: gen, snapshot: riskySnap)
        #expect(!acceptedRisky)
        #expect(coordinator.status == .idle)
    }

    @Test("Generation fencing discards stale pre-plan after self-correction cancellation")
    func generationFencingDiscardsCancelledPrePlan() {
        var coordinator = SpeculativePrePlanCoordinator()
        guard case .accepted(let gen1, _) = coordinator.begin(specID: "spec-1", goal: "帮我打开 Safari", mode: .act) else {
            Issue.record("Expected spec-1 accepted")
            return
        }
        let cancelled = coordinator.cancel(specID: "spec-1", reason: "text_changed")
        #expect(cancelled == "spec-1")
        #expect(coordinator.status == .idle)

        let lateSafariSnap = SpeculativePrePlanSnapshot(
            specID: "spec-1",
            goal: "帮我打开 Safari",
            mode: .act,
            targetAppName: "Finder",
            targetWindowTitle: "桌面",
            screenHash: 100,
            preparedAtMs: 1500,
            payload: .localCommand(.openApp(name: "Safari"))
        )
        let acceptedLate = coordinator.markReady(generation: gen1, snapshot: lateSafariSnap)
        #expect(!acceptedLate)
        #expect(coordinator.status == .idle)
    }

    @Test("Valid pre-plan promotes once and rejects stale, app-drifted, or screen-drifted commits")
    func validPrePlanPromotesOnceAndRejectsDrift() {
        var coordinator = SpeculativePrePlanCoordinator(defaultFreshnessBudgetMs: 4_000)

        // 1. Happy path: exact match within TTL promotes once, then cannot replay.
        guard case .accepted(let g1, _) = coordinator.begin(specID: "spec-10", goal: "帮我打开 Chrome 查天气", mode: .act) else {
            Issue.record("Expected accepted")
            return
        }
        let snap1 = SpeculativePrePlanSnapshot(
            specID: "spec-10",
            goal: "帮我打开 Chrome 查天气",
            mode: .act,
            targetAppName: "Finder",
            targetWindowTitle: "桌面",
            screenHash: 999,
            preparedAtMs: 1_000,
            payload: .streamedLines(
                rawLines: ["open Google Chrome"],
                parsedActions: [.openApp(name: "Google Chrome")],
                tokens: 95,
                latencyMs: 410
            )
        )
        let ready1 = coordinator.markReady(generation: g1, snapshot: snap1)
        #expect(ready1)

        let hit = coordinator.consumeIfValid(
            specID: "spec-10",
            goal: "帮我打开 Chrome 查天气。",
            mode: .act,
            currentAppName: "Finder",
            currentScreenHash: 999,
            nowMs: 2_200
        )
        #expect(hit == .hit(snap1))

        // Second consume must miss (single-use consumption).
        let replay = coordinator.consumeIfValid(
            specID: "spec-10",
            goal: "帮我打开 Chrome 查天气",
            mode: .act,
            currentAppName: "Finder",
            currentScreenHash: 999,
            nowMs: 2_300
        )
        #expect(replay == .miss(reason: "not_ready"))

        // 2. Stale TTL (> 4000ms) -> rejected
        guard case .accepted(let g2, _) = coordinator.begin(specID: "spec-11", goal: "打开计算器", mode: .act) else { return }
        let snap2 = SpeculativePrePlanSnapshot(
            specID: "spec-11",
            goal: "打开计算器",
            mode: .act,
            targetAppName: "Finder",
            targetWindowTitle: "",
            screenHash: 111,
            preparedAtMs: 1_000,
            payload: .localCommand(.openApp(name: "Calculator"))
        )
        let ready2 = coordinator.markReady(generation: g2, snapshot: snap2)
        #expect(ready2)
        let stale = coordinator.consumeIfValid(
            specID: "spec-11",
            goal: "打开计算器",
            mode: .act,
            currentAppName: "Finder",
            currentScreenHash: 111,
            nowMs: 6_500
        )
        #expect(stale == .miss(reason: "stale_preplan"))

        // 3. Screen drifted -> rejected
        guard case .accepted(let g3, _) = coordinator.begin(specID: "spec-12", goal: "点一下搜索框", mode: .act) else { return }
        let snap3 = SpeculativePrePlanSnapshot(
            specID: "spec-12",
            goal: "点一下搜索框",
            mode: .act,
            targetAppName: "Safari",
            targetWindowTitle: "首页",
            screenHash: 555,
            preparedAtMs: 2_000,
            payload: .streamedLines(
                rawLines: ["click #3"],
                parsedActions: [.click(elementId: 3, x: nil, y: nil, label: "搜索框")],
                tokens: 80,
                latencyMs: 320
            )
        )
        let ready3 = coordinator.markReady(generation: g3, snapshot: snap3)
        #expect(ready3)
        let drifted = coordinator.consumeIfValid(
            specID: "spec-12",
            goal: "点一下搜索框",
            mode: .act,
            currentAppName: "Safari",
            currentScreenHash: 777,
            nowMs: 2_400
        )
        #expect(drifted == .miss(reason: "screen_drifted"))

        // 4. Foreground app drifted -> rejected
        guard case .accepted(let g4, _) = coordinator.begin(specID: "spec-13", goal: "点一下搜索框", mode: .act) else { return }
        let snap4 = SpeculativePrePlanSnapshot(
            specID: "spec-13",
            goal: "点一下搜索框",
            mode: .act,
            targetAppName: "Safari",
            targetWindowTitle: "首页",
            screenHash: 555,
            preparedAtMs: 2_000,
            payload: .streamedLines(
                rawLines: ["click #3"],
                parsedActions: [.click(elementId: 3, x: nil, y: nil, label: "搜索框")],
                tokens: 80,
                latencyMs: 320
            )
        )
        let ready4 = coordinator.markReady(generation: g4, snapshot: snap4)
        #expect(ready4)
        let appDrifted = coordinator.consumeIfValid(
            specID: "spec-13",
            goal: "点一下搜索框",
            mode: .act,
            currentAppName: "Notes",
            currentScreenHash: 555,
            nowMs: 2_400
        )
        #expect(appDrifted == .miss(reason: "app_drifted"))
    }
}
