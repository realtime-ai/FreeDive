import LiveHarness
import Foundation
import Testing
@testable import DiveCore

@Suite("Speed & Token Optimization: Plan A (On-Demand Screenshots), Plan B (Compound Verify), Plan C (4 Burst Brakes)")
struct SpeedAndTokenOptimizationTests {

    // MARK: - Plan A: On-Demand Screenshots + Visual Frame Hash Deduplication

    @Test("Plan A omits Step 1 screenshot for pure scriptable/file goals, attaches for visual tasks")
    func step1ScriptableVsVisualPolicy() {
        let renameDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 1,
            goal: "把文件夹里的 5 张照片批量重命名为 trip-1 到 trip-5",
            mode: .act,
            appName: "Finder",
            windowTitle: "Desktop",
            screenHash: 111
        ))
        #expect(renameDecision.shouldAttachImage == false)

        let htmlDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 1,
            goal: "创建一个 hello.html 文件并用 Safari 打开",
            mode: .act,
            appName: "Finder",
            windowTitle: "Desktop",
            screenHash: 112
        ))
        #expect(htmlDecision.shouldAttachImage == false)

        // Visual inspection / drawing / video frame tasks MUST attach Step 1 screenshot.
        let drawDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 1,
            goal: "打开 excalidraw 白板帮我画一匹马",
            mode: .act,
            appName: "Google Chrome",
            windowTitle: "Excalidraw",
            screenHash: 113
        ))
        #expect(drawDecision.shouldAttachImage == true)

        let layoutCheckDecision = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 1,
            goal: "写一个 HTML 页面并看看排版好不好看",
            mode: .act,
            appName: "Safari",
            windowTitle: "Preview",
            screenHash: 114
        ))
        #expect(layoutCheckDecision.shouldAttachImage == true)
    }

    @Test("Plan A omits screenshot after verified shell receipt, but attaches on shortcut import or error")
    func shellReceiptVsErrorAndShortcut() {
        let verifiedShell = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 2,
            goal: "写 HTML 并在 Safari 打开",
            mode: .act,
            appName: "Safari",
            previousAppName: "Finder",
            windowTitle: "hello.html",
            screenHash: 202,
            lastSentScreenshotHash: 101,
            lastAction: .runShell(command: "cat > ~/Desktop/hello.html && open -a Safari ~/Desktop/hello.html && echo 'VERIFY: exists=yes bytes=642 app=Safari'"),
            lastShellOutput: "exit=0 stdout=VERIFY: exists=yes bytes=642 app=Safari"
        ))
        #expect(verifiedShell.shouldAttachImage == false)

        // Shortcut import opens an interactive confirmation sheet -> MUST attach screenshot!
        let shortcutImport = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 2,
            goal: "新建一个快捷指令",
            mode: .act,
            appName: "Shortcuts",
            previousAppName: "Finder",
            windowTitle: "Add Shortcut",
            screenHash: 203,
            lastSentScreenshotHash: 101,
            lastAction: .runShell(command: "open /tmp/Hello.shortcut"),
            lastShellOutput: "exit=0 stdout=ok"
        ))
        #expect(shortcutImport.shouldAttachImage == true)

        // Non-zero exit or brake -> MUST attach screenshot!
        let failedShell = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 2,
            goal: "批量重命名 5 张照片",
            mode: .act,
            appName: "Finder",
            previousAppName: "Finder",
            windowTitle: "Desktop",
            screenHash: 101,
            lastSentScreenshotHash: 101,
            lastAction: .runShell(command: "mv a b"),
            lastShellOutput: "exit=1 stderr=No such file",
            hadErrorOrBrake: true
        ))
        #expect(failedShell.shouldAttachImage == true)
    }

    @Test("Plan A deduplicates identical screenHash frames and honors model screenshot escape hatch")
    func frameHashDedupAndEscapeHatch() {
        let dedup = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 3,
            goal: "点击网页按钮",
            mode: .act,
            appName: "Google Chrome",
            previousAppName: "Google Chrome",
            windowTitle: "Dashboard",
            previousWindowTitle: "Dashboard",
            screenHash: 0x8A3F19C2,
            lastSentScreenshotHash: 0x8A3F19C2,
            lastAction: .click(elementId: 4, x: nil, y: nil, label: "加载更多")
        ))
        #expect(dedup.shouldAttachImage == false)

        // If the model explicitly asks for `screenshot`, always attach!
        let requested = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 4,
            goal: "点击网页按钮",
            mode: .act,
            appName: "Google Chrome",
            previousAppName: "Google Chrome",
            windowTitle: "Dashboard",
            previousWindowTitle: "Dashboard",
            screenHash: 0x8A3F19C2,
            lastSentScreenshotHash: 0x8A3F19C2,
            modelRequestedScreenshot: true
        ))
        #expect(requested.shouldAttachImage == true)

        // App switch -> always attach!
        let appSwitch = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 3,
            goal: "打开设置",
            mode: .act,
            appName: "System Settings",
            previousAppName: "Google Chrome",
            windowTitle: "Appearance",
            screenHash: 0x8A3F19C2,
            lastSentScreenshotHash: 0x8A3F19C2,
            lastAction: .openApp(name: "System Settings")
        ))
        #expect(appSwitch.shouldAttachImage == true)
    }

    @Test("Plan A text-only observation appends zero screenshots into ContextThread and parses screenshot verb")
    func textOnlyObservationZeroImageTokens() {
        var thread = ContextThread(contextWindow: 32_768)
        let input = StepInput(
            goal: "批量重命名 5 张照片",
            mode: .act,
            appName: "Finder",
            windowTitle: "Desktop",
            elements: [],
            history: [],
            jpeg: Data(repeating: 0xFF, count: 512)
        )
        let receipt = VerificationReceipt.parse(from: "exit=0 stdout=VERIFY: count=5 files=trip-1.jpg trip-2.jpg")
        #expect(receipt?.summary == "count=5 files=trip-1.jpg trip-2.jpg")

        StreamedPlanner.appendStepObservation(
            to: &thread,
            input: input,
            stepIndex: 2,
            lastOutcome: "执行重命名 → exit=0",
            screenshotDecision: .omitImage(notice: "[已省去截图]", reason: "shell_verify_receipt"),
            verificationReceipt: receipt
        )
        #expect(thread.activeScreenshotCount == 0)
        let messages = thread.projectedMessages(systemPrompt: StreamedPlanner.systemPrompt, mergeAdjacentUserMessages: true)
        let serialized = messages.description
        #expect(serialized.contains("VERIFY: count=5 files=trip-1.jpg trip-2.jpg"))
        #expect(serialized.contains("[已省去截图]"))

        // Escape hatch directive parses cleanly.
        #expect(StreamedPlanner.parseLine("screenshot", allowRethink: false) == .requestScreenshot)
        #expect(StreamedPlanner.parseLine("inspect", allowRethink: false) == .requestScreenshot)
        #expect(StreamedPlanner.callsPerStep == 5)
    }

    // MARK: - Plan C: Four Emergency Brakes for Streamed Bursts

    @Test("Plan C allows smooth safe chained burst when all 4 brakes are green")
    func burstGuardSmoothGreenLight() {
        let verdict = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .type(text: "上海明天天气", elementId: nil, x: nil, y: nil, submit: false),
            burstIndex: 1,
            previousAction: .click(elementId: 3, x: nil, y: nil, label: "地址栏"),
            expectedAppPID: 100,
            selfPID: 1,
            frontmostPID: 100,
            frontmostBundleID: "com.google.Chrome",
            frontmostAppName: "Google Chrome",
            expectedAppName: "Google Chrome",
            windowTitle: "New Tab",
            liveFocusIsEditable: true,
            newModalPopupAppeared: false
        ))
        #expect(verdict == .proceed)
    }

    @Test("Plan C Brake 1 stops blind typing when prior click missed editable focus")
    func brake1MissedEditableFocus() {
        let verdict = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .type(text: "年度报表", elementId: nil, x: nil, y: nil, submit: false),
            burstIndex: 1,
            previousAction: .click(elementId: 12, x: nil, y: nil, label: "搜索框"),
            expectedAppPID: 100,
            selfPID: 1,
            frontmostPID: 100,
            frontmostBundleID: "com.google.Chrome",
            frontmostAppName: "Google Chrome",
            expectedAppName: "Google Chrome",
            windowTitle: "Drive",
            liveFocusIsEditable: false,
            newModalPopupAppeared: false
        ))
        if case .brake(let kind, _, _) = verdict {
            #expect(kind == .focusOrPriorFailure)
        } else {
            Issue.record("Expected Brake 1 to fire when liveFocusIsEditable == false")
        }
    }

    @Test("Plan C Brake 2 stops burst on TCC permission dialog or newly appeared modal popup")
    func brake2PermissionDialogAndModalPopup() {
        let tccVerdict = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .click(elementId: 5, x: nil, y: nil, label: "保存"),
            burstIndex: 1,
            previousAction: .click(elementId: 1, x: nil, y: nil, label: "导出"),
            expectedAppPID: 100,
            selfPID: 1,
            frontmostPID: 999,
            frontmostBundleID: "com.apple.UserNotificationCenter",
            frontmostAppName: "UserNotificationCenter",
            expectedAppName: "Reminders",
            windowTitle: "提醒事项",
            newModalPopupAppeared: false
        ))
        if case .brake(let kind, _, _) = tccVerdict {
            #expect(kind == .unexpectedPopup)
        } else {
            Issue.record("Expected Brake 2 to fire on UserNotificationCenter dialog")
        }

        let modalVerdict = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .hotkey(key: "return", modifiers: []),
            burstIndex: 2,
            previousAction: .type(text: "abc", elementId: nil, x: nil, y: nil, submit: false),
            expectedAppPID: 100,
            selfPID: 1,
            frontmostPID: 100,
            frontmostBundleID: "com.apple.Notes",
            frontmostAppName: "Notes",
            expectedAppName: "Notes",
            windowTitle: "备忘录",
            newModalPopupAppeared: true
        ))
        if case .brake(let kind, _, _) = modalVerdict {
            #expect(kind == .unexpectedPopup)
        } else {
            Issue.record("Expected Brake 2 to fire on new modal sheet/dialog")
        }
    }

    @Test("Plan C Brake 3 stops burst when foreground window is stolen by another app")
    func brake3WindowStolen() {
        let verdict = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .type(text: "下午 3 点评审", elementId: nil, x: nil, y: nil, submit: false),
            burstIndex: 1,
            previousAction: .click(elementId: 2, x: nil, y: nil, label: "正文"),
            expectedAppPID: 100,
            selfPID: 1,
            frontmostPID: 205,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "微信",
            expectedAppName: "备忘录",
            windowTitle: "会议纪要",
            liveFocusIsEditable: true,
            newModalPopupAppeared: false
        ))
        if case .brake(let kind, _, let hint) = verdict {
            #expect(kind == .windowStolen)
            #expect(hint.contains("微信"))
        } else {
            Issue.record("Expected Brake 3 to fire when foreground app changed unexpectedly")
        }
    }

    @Test("Plan C Brake 4 isolates sensitive actions (send/delete/pay/chat submit) out of bursts")
    func brake4SensitiveActionIsolated() {
        let sendClick = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .click(elementId: 9, x: nil, y: nil, label: "发送"),
            burstIndex: 2,
            previousAction: .type(text: "好的，明天见", elementId: nil, x: nil, y: nil, submit: false),
            resolvedElementTitle: "发送",
            expectedAppPID: 205,
            selfPID: 1,
            frontmostPID: 205,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "微信",
            expectedAppName: "微信",
            windowTitle: "张三",
            liveFocusIsEditable: true,
            newModalPopupAppeared: false
        ))
        if case .brake(let kind, _, _) = sendClick {
            #expect(kind == .sensitiveActionIsolated)
        } else {
            Issue.record("Expected Brake 4 to isolate clicking 发送 inside a burst")
        }

        let chatReturn = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .hotkey(key: "return", modifiers: []),
            burstIndex: 2,
            previousAction: .type(text: "你好", elementId: nil, x: nil, y: nil, submit: false),
            expectedAppPID: 205,
            selfPID: 1,
            frontmostPID: 205,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "微信",
            expectedAppName: "微信",
            windowTitle: "张三",
            liveFocusIsEditable: true,
            newModalPopupAppeared: false
        ))
        if case .brake(let kind, _, _) = chatReturn {
            #expect(kind == .sensitiveActionIsolated)
        } else {
            Issue.record("Expected Brake 4 to isolate pressing Return to send in a chat window")
        }

        // Pressing Return in a standalone turn (burstIndex == 0) is allowed cleanly.
        let standaloneSend = BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: .click(elementId: 9, x: nil, y: nil, label: "发送"),
            burstIndex: 0,
            resolvedElementTitle: "发送",
            expectedAppPID: 205,
            selfPID: 1,
            frontmostPID: 205,
            frontmostBundleID: "com.tencent.xinWeChat",
            frontmostAppName: "微信",
            expectedAppName: "微信",
            windowTitle: "张三"
        ))
        #expect(standaloneSend == .proceed)
    }

    @Test("Plan A always attaches a fresh screenshot after rightClick or hover even with identical frame hash")
    func rightClickAndHoverAlwaysAttachScreenshot() {
        let afterRightClick = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 8,
            goal: "帮我撤回消息",
            mode: .act,
            appName: "企业微信",
            previousAppName: "企业微信",
            windowTitle: "企业微信",
            previousWindowTitle: "企业微信",
            screenHash: 999_999,
            lastSentScreenshotHash: 999_999,
            lastAction: .rightClick(elementId: 1, x: nil, y: nil, label: "消息气泡")
        ))
        #expect(afterRightClick == .attachImage(reason: "context_menu_or_hover"))

        let afterHover = ScreenshotPolicy.evaluate(ScreenshotDecisionInput(
            stepIndex: 4,
            goal: "展开悬停菜单",
            mode: .act,
            appName: "Safari",
            previousAppName: "Safari",
            windowTitle: "Home",
            previousWindowTitle: "Home",
            screenHash: 888_888,
            lastSentScreenshotHash: 888_888,
            lastAction: .hover(elementId: nil, x: 400, y: 300, label: "行操作")
        ))
        #expect(afterHover == .attachImage(reason: "context_menu_or_hover"))
    }
}
