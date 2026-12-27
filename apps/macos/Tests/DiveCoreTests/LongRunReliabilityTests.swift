import LiveHarness
import Foundation
import Testing
@testable import DiveCore

@Suite("Long-Run Reliability: Progress Board, Progress Watchdog & Capture Recovery")
struct LongRunReliabilityTests {

    // MARK: - Pillar 1: Pinned Progress Board

    @Test("Pinned progress board survives ContextThread batch pruning and compaction")
    func pinnedProgressBoardSurvivesPruning() {
        var board = ProgressBoard(goal: "整理桌面 50 份合同并归档到飞书")
        board.recordStepOutcome(
            actions: [.openApp(name: "Finder")],
            summary: "打开 Finder",
            appName: "Finder",
            windowTitle: "Desktop"
        )
        board.recordStepOutcome(
            actions: [.runShell(command: "ls ~/Desktop")],
            summary: "扫描合同目录",
            appName: "Finder",
            windowTitle: "Desktop",
            shellOutput: "exit=0 stdout=50 files"
        )
        board.recordOpenIssue("第 12 份合同为扫描件，稍后需 OCR")

        let limits = ContextLimits(
            contextWindow: 10_000,
            workingBudget: 10_000,
            observe: 5_000,
            reflect: 2_500,
            pruneHigh: 3_000,
            pruneLow: 1_500,
            keepTail: 1_000
        )
        var thread = ContextThread(limits: limits, keepScreenshots: 1)
        thread.setPinnedProgressBoard(board.flushForContext())
        thread.appendInstruction("整理桌面 50 份合同并归档到飞书")

        // Push enough screenshots and states to trigger aggressive batch pruning + compaction.
        let fakeJPEG = Data(repeating: 0xAB, count: 64)
        for i in 1...8 {
            thread.appendState(app: "Finder", head: "步骤 \(i)", stateBody: String(repeating: "控件\(i) ", count: 120))
            thread.appendScreenshot(jpeg: fakeJPEG, caption: "截图 \(i)")
            thread.appendAssistantText("click #\(i)")
        }

        let report = thread.prune(systemPrompt: "BASE_SYSTEM_PROMPT")
        #expect(report.prunedCount > 0)
        thread.compact()

        let effective = thread.effectiveSystemPrompt("BASE_SYSTEM_PROMPT")
        #expect(effective.contains("<progress-board>"))
        #expect(effective.contains("总目标：整理桌面 50 份合同并归档到飞书"))
        #expect(effective.contains("已打开应用：Finder"))
        #expect(effective.contains("脚本执行成功：扫描合同目录"))
        #expect(effective.contains("第 12 份合同为扫描件"))
    }

    @Test("ProgressBoard rolls old milestones into archive count and respects char budget")
    func progressBoardRollingAndBudget() {
        var board = ProgressBoard(goal: "连续处理多个报表文件并汇总发送给团队")
        for i in 1...16 {
            board.recordMilestone("已完成第 \(i) 个季度的财务对账与表头校验")
        }
        #expect(board.totalCompletedMilestones == 16)
        #expect(board.completedMilestones.count == ProgressBoard.maxVisibleMilestones)
        #expect(board.archivedMilestoneCount == 6)

        let rendered = board.renderForPrompt()
        #expect(rendered.contains("前期已完成 6 项阶段操作"))
        #expect(rendered.count <= ProgressBoard.maxRenderedChars)
    }

    @Test("ProgressBoard KV-cache flush cadence avoids unnecessary prefix churn")
    func progressBoardFlushCadence() {
        var board = ProgressBoard(goal: "批量核对表格")
        // Initial state should flush once.
        #expect(board.shouldFlushToContext() == true)
        _ = board.flushForContext()
        #expect(board.shouldFlushToContext() == false)

        // Minor click in same app without milestone should not force immediate flush.
        board.recordStepOutcome(
            actions: [.click(elementId: 1, x: nil, y: nil, label: "单元格")],
            summary: "点击单元格",
            appName: "Numbers",
            windowTitle: "Q4.numbers"
        )
        // First time entering Numbers sets phase (important), so flush once.
        _ = board.flushForContext()

        for step in 1...7 {
            board.recordStepOutcome(
                actions: [.click(elementId: step + 1, x: nil, y: nil, label: "单元格")],
                summary: "点击单元格 \(step)",
                appName: "Numbers",
                windowTitle: "Q4.numbers"
            )
            if step < 7 {
                #expect(board.shouldFlushToContext(periodicInterval: 8) == false)
            }
        }
        // On a prune boundary, flush immediately.
        #expect(board.shouldFlushToContext(justPruned: true) == true)
    }

    // MARK: - Pillar 2: Effective Progress Watchdog

    @Test("ProgressWatchdog stays healthy on normal progression and distinct creative/shell steps")
    func watchdogHealthyProgression() {
        var watchdog = ProgressWatchdog()
        for i in 1...15 {
            let verdict = watchdog.evaluate(ProgressObservation(
                screenHash: UInt64(100 + i),
                controlFingerprint: UInt64(200 + i),
                actionKey: "click:\(i)",
                actionSummary: "点击第 \(i) 项",
                actionSucceeded: true,
                milestoneAdvanced: i % 5 == 0,
                isDistinctCreativeOrShellAction: false,
                nowMs: Double(i * 1000)
            ))
            #expect(verdict == .healthy)
        }

        // Distinct canvas strokes on the same static canvas AX tree must NOT trigger false alarms.
        for stroke in 1...10 {
            let verdict = watchdog.evaluate(ProgressObservation(
                screenHash: 999,
                controlFingerprint: 888,
                actionKey: "draw:\(stroke)",
                actionSummary: "绘制笔画 \(stroke)",
                actionSucceeded: true,
                milestoneAdvanced: false,
                isDistinctCreativeOrShellAction: true,
                nowMs: Double(20_000 + stroke * 500)
            ))
            #expect(verdict == .healthy)
        }
    }

    @Test("ProgressWatchdog detects A<->B oscillation, switches strategy, then suspends for human")
    func watchdogDetectsOscillationAndEscalates() {
        var watchdog = ProgressWatchdog(config: .init(
            noProgressThreshold: 5,
            postSwitchGraceSteps: 4,
            maxStrategySwitches: 2,
            consecutiveFailureThreshold: 4,
            frozenAXThreshold: 7,
            maxStalledDurationMs: nil
        ))

        var switches = 0
        var suspended = false
        for i in 0..<24 {
            let stateA = (i % 2 == 0)
            let verdict = watchdog.evaluate(ProgressObservation(
                screenHash: stateA ? 1001 : 1002,
                controlFingerprint: stateA ? 5001 : 5002,
                actionKey: stateA ? "click:tabA" : "click:tabB",
                actionSummary: stateA ? "点击标签 A" : "点击标签 B",
                actionSucceeded: true,
                milestoneAdvanced: false,
                nowMs: Double(i * 1000)
            ))
            switch verdict {
            case .healthy:
                break
            case .switchStrategy(_, _, let attempt):
                switches = attempt
            case .suspendForHuman:
                suspended = true
            }
            if suspended { break }
        }

        #expect(switches == 2)
        #expect(suspended == true)
    }

    @Test("ProgressWatchdog catches frozen AX hidden behind animated visual jitter")
    func watchdogDetectsFrozenAXBehindVisualJitter() {
        var watchdog = ProgressWatchdog(config: .init(
            noProgressThreshold: 5,
            postSwitchGraceSteps: 3,
            maxStrategySwitches: 1,
            consecutiveFailureThreshold: 4,
            frozenAXThreshold: 4,
            maxStalledDurationMs: nil
        ))

        var sawSwitch = false
        var sawSuspend = false
        for i in 1...15 {
            // screenHash changes every step (e.g., loading spinner or clock),
            // while controlFingerprint never moves.
            let verdict = watchdog.evaluate(ProgressObservation(
                screenHash: UInt64(50_000 + i),
                controlFingerprint: 777_777,
                actionKey: "click:submit",
                actionSummary: "点击提交按钮",
                actionSucceeded: true,
                milestoneAdvanced: false,
                nowMs: Double(i * 1000)
            ))
            switch verdict {
            case .switchStrategy: sawSwitch = true
            case .suspendForHuman: sawSuspend = true
            case .healthy: break
            }
            if sawSuspend { break }
        }

        #expect(sawSwitch == true)
        #expect(sawSuspend == true)
    }

    @Test("ProgressWatchdog resets strikes after real milestone or human intervention")
    func watchdogResetsAfterMilestoneOrHuman() {
        var watchdog = ProgressWatchdog(config: .init(
            noProgressThreshold: 3,
            postSwitchGraceSteps: 3,
            maxStrategySwitches: 2,
            consecutiveFailureThreshold: 3,
            frozenAXThreshold: 5,
            maxStalledDurationMs: nil
        ))

        // Trigger first strategy switch via consecutive failures.
        var switched = false
        for i in 1...3 {
            let v = watchdog.evaluate(ProgressObservation(
                screenHash: 1,
                controlFingerprint: 1,
                actionKey: "shell:bad\(i)",
                actionSummary: "命令失败 \(i)",
                actionSucceeded: false,
                nowMs: Double(i * 1000)
            ))
            if case .switchStrategy = v { switched = true }
        }
        #expect(switched == true)
        #expect(watchdog.strategySwitchCount == 1)

        // A genuine milestone clears strikes.
        let recovered = watchdog.evaluate(ProgressObservation(
            screenHash: 2,
            controlFingerprint: 2,
            actionKey: "shell:good",
            actionSummary: "命令成功",
            actionSucceeded: true,
            milestoneAdvanced: true,
            nowMs: 5000
        ))
        #expect(recovered == .healthy)
        #expect(watchdog.strategySwitchCount == 0)

        // Human intervention also resets cleanly.
        watchdog.resetAfterHumanIntervention(nowMs: 6000)
        #expect(watchdog.noProgressStreak == 0)
        #expect(watchdog.frozenAXStreak == 0)
        #expect(watchdog.strategySwitchCount == 0)
    }

    @Test("TaskSessionState transitions cleanly on progressBoardUpdated and suspended events")
    func taskSessionStateSuspendedAndBoard() {
        var state = TaskSessionState()
        guard let id = state.start(maxSteps: 0, message: "启动") else {
            Issue.record("expected start to return task ID")
            return
        }
        let board = ProgressBoard(goal: "长任务")
        state.receive(.progressBoardUpdated(board.snapshot), from: id)
        #expect(state.progressBoard?.goal == "长任务")
        #expect(state.isActive == true)

        state.receive(.suspended("持续无进展已暂停"), from: id)
        #expect(state.phase == .suspended)
        #expect(state.isActive == false)
        #expect(state.hasResult == true)
        #expect(state.message == "持续无进展已暂停")
    }

    // MARK: - Pillar 4: Capture Stream Recovery Policy

    @Test("CaptureRecoveryPolicy distinguishes recoverable -3821 from fatal user stop / permission loss")
    func captureRecoveryClassification() {
        let sysStop = CaptureRecoveryPolicy.classify(
            domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
            code: -3821,
            localizedDescription: "system stopped",
            hasScreenRecordingPermission: true
        )
        if case .recoverable = sysStop {} else {
            Issue.record("Expected -3821 to be recoverable")
        }

        let userStop = CaptureRecoveryPolicy.classify(
            domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
            code: -3817,
            localizedDescription: "user stopped",
            hasScreenRecordingPermission: true
        )
        if case .fatal = userStop {} else {
            Issue.record("Expected -3817 to be fatal")
        }

        let noPerm = CaptureRecoveryPolicy.classify(
            domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
            code: -3821,
            localizedDescription: "system stopped",
            hasScreenRecordingPermission: false
        )
        if case .fatal = noPerm {} else {
            Issue.record("Expected revoked permission to be fatal")
        }

        let goneWindow = CaptureRecoveryPolicy.classify(
            domain: "local.skydive.capture",
            code: -1,
            localizedDescription: "window gone",
            hasScreenRecordingPermission: true,
            isLockedWindowGone: true
        )
        if case .fatal = goneWindow {} else {
            Issue.record("Expected closed locked window to be fatal")
        }
    }

    @Test("CaptureRecoveryPolicy backs off exponentially, resets on recovery, and caps flapping")
    func captureRecoveryBackoffAndWindowLimit() {
        var policy = CaptureRecoveryPolicy(
            maxConsecutiveAttempts: 3,
            maxWindowRecoveries: 5,
            windowDurationMs: 60_000,
            baseDelayMs: 300,
            maxDelayMs: 2_000
        )

        let err = CaptureRecoveryPolicy.FailureClass.recoverable(reason: "系统中断（-3821）")
        let d1 = policy.nextDecision(for: err, nowMs: 1_000)
        let d2 = policy.nextDecision(for: err, nowMs: 2_000)
        let d3 = policy.nextDecision(for: err, nowMs: 3_000)
        let d4 = policy.nextDecision(for: err, nowMs: 4_000)

        #expect(d1 == .retry(attempt: 1, maxAttempts: 3, delayMs: 300, reason: "系统中断（-3821）"))
        #expect(d2 == .retry(attempt: 2, maxAttempts: 3, delayMs: 600, reason: "系统中断（-3821）"))
        #expect(d3 == .retry(attempt: 3, maxAttempts: 3, delayMs: 1_200, reason: "系统中断（-3821）"))
        if case .giveUp = d4 {} else {
            Issue.record("Expected giveUp after exceeding maxConsecutiveAttempts")
        }

        // Recovering resets consecutive attempts and increments totalRecoveries.
        policy.markRecovered()
        #expect(policy.consecutiveAttempts == 0)
        #expect(policy.totalRecoveries == 1)

        // Two more recoveries hit maxWindowRecoveries (3 + 2 = 5 in 60s), then 6th gives up.
        _ = policy.nextDecision(for: err, nowMs: 10_000)
        policy.markRecovered()
        _ = policy.nextDecision(for: err, nowMs: 20_000)
        policy.markRecovered()
        let flapStop = policy.nextDecision(for: err, nowMs: 25_000)
        if case .giveUp = flapStop {} else {
            Issue.record("Expected giveUp when window flapping cap is exceeded")
        }
    }
}
