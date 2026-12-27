import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct ChangeGateAndSafetyTests {
    @Test func changeGateRequiresSignificantDelta() {
        var gate = ChangeGate(pixelDeltaThreshold: 28, changedRatioThreshold: 0.025)
        var frame = [UInt8](repeating: 100, count: 1000)

        // First frame always triggers
        let first = gate.evaluate(frame)
        #expect(first.changed)
        #expect(first.ratio == 1.0)

        // Identical frame skipped
        let same = gate.evaluate(frame)
        #expect(!same.changed)
        #expect(same.ratio == 0)

        // Small jitter below pixel threshold skipped
        for i in 0..<200 { frame[i] = 115 }
        #expect(!gate.evaluate(frame).changed)

        // Small region (1% < 2.5%) with large delta still skipped
        frame = [UInt8](repeating: 100, count: 1000)
        for i in 0..<10 { frame[i] = 220 }
        #expect(!gate.evaluate(frame).changed)

        // Significant change (4% >= 2.5% with delta 120 >= 28) triggers!
        for i in 0..<40 { frame[i] = 220 }
        let big = gate.evaluate(frame)
        #expect(big.changed)
        #expect(big.ratio >= 0.04)

        // Next identical frame is skipped again
        #expect(!gate.evaluate(frame).changed)

        // Reset forces next frame through
        gate.reset()
        #expect(gate.evaluate(frame).changed)
    }

    @Test func safetyPolicyAllowsAllActionsWhenDisabled() {
        let payBtn = WindowElement(id: 5, role: "AXButton", title: "立即支付 ¥899", x: 500, y: 500, width: 100, height: 40)
        #expect(SafetyPolicy.evaluate(
            action: .click(elementId: 5, x: 550, y: 520, label: "立即支付"),
            element: payBtn, appName: "Safari", windowTitle: "结账"
        ) == .allow)

        #expect(SafetyPolicy.evaluate(
            action: .hotkey(key: "backspace", modifiers: ["cmd"]),
            element: nil, appName: "Finder", windowTitle: "下载"
        ) == .allow)

        #expect(SafetyPolicy.evaluate(
            action: .type(text: "rm -rf /tmp/demo", elementId: nil, x: nil, y: nil, submit: true),
            element: nil, appName: "Terminal", windowTitle: "zsh"
        ) == .allow)

        #expect(SafetyPolicy.evaluate(
            action: .click(elementId: nil, x: 585, y: 232, label: ""),
            element: WindowElement(id: 0, role: "AXButton", title: "Post", x: 0, y: 0, width: 0, height: 0),
            appName: "Google Chrome",
            windowTitle: "Home / X"
        ) == .allow)
    }

    @Test func loopGuardTriggersReflectionThenStops() {
        var guardState = LoopGuard(maxReflections: 2)
        let action = AgentAction.click(elementId: 2, x: 300, y: 400, label: "下一步")

        // 1st check passes; record execution
        #expect(guardState.checkBeforeExecute(screenHash: 0xAA, action: action) == .ok)
        guardState.recordExecuted(screenHash: 0xAA, action: action)

        // Same action on unchanged screen triggers reflection once without double-counting
        let second = guardState.checkBeforeExecute(screenHash: 0xAA, action: action)
        guard case .needsReflection = second else {
            Issue.record("Expected slow reflection on repeated stagnant action")
            return
        }

        // If model STILL picks the identical action even after reflection on same screen -> stop
        let third = guardState.checkBeforeExecute(screenHash: 0xAA, action: action)
        guard case .stop = third else {
            Issue.record("Expected hard stop when identical action persists after reflection")
            return
        }

        // Different action on the same screen is allowed cleanly
        let altAction = AgentAction.click(elementId: 3, x: 500, y: 420, label: "输入框")
        #expect(guardState.checkBeforeExecute(screenHash: 0xAA, action: altAction) == .ok)
    }

    @Test func loopGuardPreventsConsecutiveWaitSpam() {
        var guardState = LoopGuard(maxReflections: 2)
        let waitAction = AgentAction.wait(ms: 800, reason: "等待加载")
        #expect(guardState.checkBeforeExecute(screenHash: 0xBB, action: waitAction) == .ok)
        guardState.recordExecuted(screenHash: 0xBB, action: waitAction)

        // Second consecutive wait immediately triggers reflection instead of sleeping blindly
        let second = guardState.checkBeforeExecute(screenHash: 0xBB, action: waitAction)
        guard case .needsReflection = second else {
            Issue.record("Expected reflection on consecutive wait")
            return
        }
    }

    @Test func loopGuardAllowsDifferentActionsOnQuietScreenThenReflects() {
        var guardState = LoopGuard(maxReflections: 2)
        // 4 different actions on a quiet screen (stagnantSteps reaches 3)
        for i in 1...4 {
            let action = AgentAction.click(elementId: i, x: 100 + i * 50, y: 200, label: "控件\(i)")
            #expect(guardState.checkBeforeExecute(screenHash: 0xCC, action: action) == .ok)
            guardState.recordExecuted(screenHash: 0xCC, action: action)
        }
        // Next quiet step requests a fast retry hint once, not an immediate stop
        let action5 = AgentAction.click(elementId: 5, x: 350, y: 300, label: "控件5")
        guard case .needsReflection = guardState.checkBeforeExecute(screenHash: 0xCC, action: action5) else {
            Issue.record("Expected retry hint on quiet screen")
            return
        }
        // Re-checking at the same stagnation level allows the retried action
        #expect(guardState.checkBeforeExecute(screenHash: 0xCC, action: action5) == .ok)
        guardState.recordExecuted(screenHash: 0xCC, action: action5)

        // Continuing without screen change reaches stagnantSteps == 5 -> stop and hand back to user
        let action6 = AgentAction.click(elementId: 6, x: 400, y: 300, label: "控件6")
        #expect(guardState.checkBeforeExecute(screenHash: 0xCC, action: action6) == .ok)
        guardState.recordExecuted(screenHash: 0xCC, action: action6)
        let action7 = AgentAction.click(elementId: 7, x: 450, y: 300, label: "控件7")
        guard case .stop = guardState.checkBeforeExecute(screenHash: 0xCC, action: action7) else {
            Issue.record("Expected stop and user handoff after 5 stagnant steps")
            return
        }
    }

    @Test func loopGuardBlocksDuplicateSubmittedTextAndConsecutiveIdenticalActionsAcrossHashes() {
        var guardState = LoopGuard(maxReflections: 2)
        // Step 1 submits "你好" in WeCom
        #expect(guardState.checkTypeText("你好", appName: "企业微信", windowTitle: "企业微信") == .ok)
        guardState.recordSubmittedText("你好", appName: "企业微信", windowTitle: "企业微信")

        // Step 2 tries to type "你好" again -> blocked immediately with retry/verify hint
        guard case .needsReflection = guardState.checkTypeText("你好", appName: "企业微信", windowTitle: "企业微信") else {
            Issue.record("Expected immediate duplicate-send guard")
            return
        }
        // Step 3 STILL tries to type "你好" -> hard stop to prevent double/triple send!
        guard case .stop = guardState.checkTypeText("你好", appName: "企业微信", windowTitle: "企业微信") else {
            Issue.record("Expected hard stop on repeated duplicate send")
            return
        }

        // Focused field already contains "sample-user" -> block redundant re-typing
        guard case .needsReflection = guardState.checkTypeText("sample-user", appName: "企业微信", windowTitle: "企业微信", focusedField: "AXTextField =sample-user") else {
            Issue.record("Expected guard when focused field already contains target text")
            return
        }

        // Same click repeated across different screen hashes (e.g. minor pixel drift) triggers reflection then stop
        let clickSearch = AgentAction.click(elementId: 1, x: nil, y: nil, label: "搜索框")
        #expect(guardState.checkBeforeExecute(screenHash: 0x11, action: clickSearch) == .ok)
        guardState.recordExecuted(screenHash: 0x11, action: clickSearch)
        #expect(guardState.checkBeforeExecute(screenHash: 0x22, action: clickSearch) == .ok)
        guardState.recordExecuted(screenHash: 0x22, action: clickSearch)
        guard case .needsReflection = guardState.checkBeforeExecute(screenHash: 0x33, action: clickSearch) else {
            Issue.record("Expected cross-hash consecutive duplicate action warning on 3rd attempt")
            return
        }
        guard case .stop = guardState.checkBeforeExecute(screenHash: 0x44, action: clickSearch) else {
            Issue.record("Expected stop on 4th consecutive identical action")
            return
        }
    }

    @Test func loopGuardAllowsDistinctCanvasStrokesWithoutStagnantAbort() {
        var guardState = LoopGuard(maxReflections: 2)
        // Drawing 6 distinct strokes on a large canvas where coarse screenHash stays constant must not false-abort.
        for i in 0..<6 {
            let stroke = AgentAction.drawPath(
                points: [NormalizedPoint(x: 300 + i * 40, y: 400), NormalizedPoint(x: 340 + i * 40, y: 580)],
                label: "笔画\(i + 1)"
            )
            #expect(guardState.checkBeforeExecute(screenHash: 0xDEAD, action: stroke) == .ok)
            guardState.recordExecuted(screenHash: 0xDEAD, action: stroke)
        }
        // Repeating the EXACT same stroke on the same screen still gets caught.
        let dup = AgentAction.drawPath(
            points: [NormalizedPoint(x: 300, y: 400), NormalizedPoint(x: 340, y: 580)],
            label: "重复笔画"
        )
        guard case .needsReflection = guardState.checkBeforeExecute(screenHash: 0xDEAD, action: dup) else {
            Issue.record("Expected duplicate canvas stroke to trigger reflection")
            return
        }
    }

    @Test func loopGuardAllowsConsecutiveElementScrollsAcrossFrames() {
        var guardState = LoopGuard(maxReflections: 2)
        let s = AgentAction.scrollElement(direction: .down, amount: 5, elementId: 12, label: "侧栏")
        for i in 1...4 {
            #expect(guardState.checkBeforeExecute(screenHash: UInt64(0x100 + i), action: s) == .ok)
            guardState.recordExecuted(screenHash: UInt64(0x100 + i), action: s)
        }
    }

    @Test func loopGuardAllowsCalculator99x100WhenAXStateAdvancesDespiteStaticRevision() {
        // Reproduces #Daily:#29: clicking "9" twice (and "0" three times for 1000) in Calculator
        // when the 1080p capture revision stays at 1 (<0.3% pixels changed) while AX display text updates.
        var guardState = LoopGuard(maxReflections: 2)
        let click9 = AgentAction.click(elementId: 9, x: nil, y: nil, label: "9")
        let click0 = AgentAction.click(elementId: 10, x: nil, y: nil, label: "0")

        // Step 1: display shows "0" (rev=1, uiDigest=1) -> click "9"
        guardState.observeFrame(revision: 1, screenHash: 0x1001, uiStateDigest: 1)
        #expect(guardState.checkBeforeExecute(screenHash: 0x1001, action: click9) == .ok)
        guardState.recordExecuted(screenHash: 0x1001, action: click9)

        // Step 2: display updated to "9" (rev STILL 1, uiDigest=2) -> second click "9" MUST succeed!
        guardState.observeFrame(revision: 1, screenHash: 0x1002, uiStateDigest: 2)
        #expect(guardState.checkBeforeExecute(screenHash: 0x1002, action: click9) == .ok)
        guardState.recordExecuted(screenHash: 0x1002, action: click9)

        // Repeated "0" presses for 1000 (4 consecutive presses) succeed as long as UI digest advances.
        for i in 1...4 {
            let digest = UInt64(10 + i)
            let hash = UInt64(0x2000 + i)
            guardState.observeFrame(revision: 1, screenHash: hash, uiStateDigest: digest)
            #expect(guardState.checkBeforeExecute(screenHash: hash, action: click0) == .ok)
            guardState.recordExecuted(screenHash: hash, action: click0)
        }

        // If a click genuinely fails to change BOTH revision and AX UI digest (missed/broken click),
        // LoopGuard MUST still catch the duplicate on the very next retry!
        guardState.observeFrame(revision: 1, screenHash: 0x2099, uiStateDigest: 14)
        guard case .needsReflection = guardState.checkBeforeExecute(screenHash: 0x2099, action: click0) else {
            Issue.record("Expected LoopGuard to still catch stagnant duplicate click when neither rev nor AX digest changed")
            return
        }
    }
}

extension ChangeGateAndSafetyTests {
    @Test func safetyPolicyAllowsRoutineReversibleActions() {
        // Closing the app window / quitting an app is reversible -> auto-execute.
        let quit = SafetyPolicy.evaluate(action: .hotkey(key: "q", modifiers: ["cmd"]), element: nil, appName: "Safari", windowTitle: "")
        #expect(quit == .allow)

        for title in ["移除筛选", "清空搜索", "退出登录", "提交", "Submit", "立即支付", "永久删除", "发布", "Post", "Send"] {
            let verdict = SafetyPolicy.evaluate(
                action: .click(elementId: 1, x: 100, y: 100, label: title),
                element: WindowElement(id: 1, role: "AXButton", title: title, x: 80, y: 80, width: 40, height: 30),
                appName: "Safari", windowTitle: "X"
            )
            #expect(verdict == .allow, "Expected \(title) to auto-execute")
        }
    }
}
