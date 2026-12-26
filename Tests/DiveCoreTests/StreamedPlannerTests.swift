import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct StreamedPlannerTests {
    @Test func lineBufferSplitsArbitraryDeltasAndFlushesTrailing() {
        var buf = StreamedPlanner.LineBuffer()
        #expect(buf.push("cli") == [])
        #expect(buf.push("ck #1 搜索框\r\nty") == ["click #1 搜索框"])
        #expect(buf.push("pe SGLang\nenter") == ["type SGLang"])
        #expect(buf.flush() == "enter")
        #expect(buf.flush() == nil)
    }

    @Test func parsesSSEChunksUsageAndDone() {
        let deltaLine = #"data: {"choices":[{"delta":{"content":"click #1\n"}}]}"#
        #expect(StreamedPlanner.parseSSELine(deltaLine) == .delta("click #1\n"))

        let usageLine = #"data: {"choices":[],"usage":{"prompt_tokens":420,"completion_tokens":14}}"#
        #expect(StreamedPlanner.parseSSELine(usageLine) == .usage(prompt: 420, completion: 14))

        #expect(StreamedPlanner.parseSSELine("data: [DONE]") == .done)
        #expect(StreamedPlanner.parseSSELine(": keep-alive") == .ignore)
    }

    @Test func bareElementCommandsGetLabelFromAXList() {
        let titles = [2: "Post", 5: "Account menu"]
        guard case .action(let click, false)? = StreamedPlanner.parseLine("click #2") else {
            Issue.record("Expected a parsed click")
            return
        }
        #expect(click == .click(elementId: 2, x: nil, y: nil, label: ""))
        let filled = click.filledLabel { titles[$0] }
        #expect(filled == .click(elementId: 2, x: nil, y: nil, label: "Post"))
        #expect(filled.shortDescription == "点击「Post」")
        // A label the model did write is kept; coordinate clicks are untouched.
        let named = AgentAction.rightClick(elementId: 5, x: nil, y: nil, label: "头像")
        #expect(named.filledLabel { titles[$0] } == named)
        let coord = AgentAction.click(elementId: nil, x: 222, y: 680, label: "")
        #expect(coord.filledLabel { titles[$0] } == coord)
    }

    @Test func parsesDSLVerbsAndEndsStepBoundaries() {
        // Non-step-ending actions
        #expect(StreamedPlanner.parseLine("click #1 搜索框") == .action(.click(elementId: 1, x: nil, y: nil, label: "搜索框"), endsStep: false))
        #expect(StreamedPlanner.parseLine("click 320 240 搜索框") == .action(.click(elementId: nil, x: 320, y: 240, label: "搜索框"), endsStep: false))
        #expect(StreamedPlanner.parseLine("type SGLang hello") == .action(.type(text: "SGLang hello", elementId: nil, x: nil, y: nil, submit: false), endsStep: false))
        #expect(StreamedPlanner.parseLine("type #2 my dive") == .action(.type(text: "my dive", elementId: 2, x: nil, y: nil, submit: false), endsStep: false))
        #expect(StreamedPlanner.parseLine("hotkey cmd+l") == .action(.hotkey(key: "l", modifiers: ["cmd"]), endsStep: false))
        #expect(StreamedPlanner.parseLine("escape") == .action(.hotkey(key: "escape", modifiers: []), endsStep: false))

        // Step-ending actions (ENDS_STEP)
        #expect(StreamedPlanner.parseLine("enter") == .action(.hotkey(key: "return", modifiers: []), endsStep: true))
        #expect(StreamedPlanner.parseLine("tab") == .action(.hotkey(key: "tab", modifiers: []), endsStep: true))
        #expect(StreamedPlanner.parseLine("scroll down 6") == .action(.scroll(direction: .down, amount: 6, x: nil, y: nil), endsStep: true))
        #expect(StreamedPlanner.parseLine("goto https://x.com") == .action(.openURL(URL(string: "https://x.com")!), endsStep: true))
        #expect(StreamedPlanner.parseLine("open_app Safari") == .action(.openApp(name: "Safari"), endsStep: true))
        #expect(StreamedPlanner.parseLine("wait 800") == .action(.wait(ms: 800, reason: "等待画面变化"), endsStep: true))
        #expect(StreamedPlanner.parseLine("done 消息已发送") == .action(.done(summary: "消息已发送"), endsStep: true))
        #expect(StreamedPlanner.parseLine("fail 找不到联系人") == .action(.fail(reason: "找不到联系人"), endsStep: true))
        #expect(StreamedPlanner.parseLine("ignore") == .ignore)
        #expect(StreamedPlanner.parseLine("rethink 页面有多组重名按钮", allowRethink: true) == .rethink("页面有多组重名按钮"))
        #expect(StreamedPlanner.parseLine("rethink 页面复杂", allowRethink: false) == nil)

        // Markdown/list stripping & unsafe URL rejection
        #expect(StreamedPlanner.parseLine("1. click #3 发送") == .action(.click(elementId: 3, x: nil, y: nil, label: "发送"), endsStep: false))
        #expect(StreamedPlanner.parseLine("```text") == nil)
        #expect(StreamedPlanner.parseLine("goto file:///etc/passwd") == nil)
        #expect(StreamedPlanner.parseLine("click 1500 200 out") == nil)
    }

    @Test func stage1ChainingAllowsOnlyDeterministicContinuations() {
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.type(text: "SGLang", elementId: nil, x: nil, y: nil, submit: false)))
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.type(text: "SGLang", elementId: 1, x: nil, y: nil, submit: false)))
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.hotkey(key: "return", modifiers: [])))
        // AX-id clicks are re-validated before execution, so they may be chained (e.g. click #1 → type → click #2 Post).
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.click(elementId: 2, x: nil, y: nil, label: "按钮")))
        // Blind coordinate clicks stay disallowed mid-stream.
        #expect(!StreamedPlanner.isAllowedChainedFollowUp(.click(elementId: nil, x: 500, y: 500, label: "")))
        // Canvas drag and freehand drawPath may be chained after selecting a drawing tool.
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.drag(fromX: 300, fromY: 400, toX: 600, toY: 550, label: "身体")))
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.drawPath(points: [NormalizedPoint(x: 300, y: 400), NormalizedPoint(x: 500, y: 380)], label: "马背")))
    }

    @Test func parsesDragAndDrawPathCanvasVerbs() {
        #expect(StreamedPlanner.parseLine("drag 350 420 620 560 马身椭圆") == .action(
            .drag(fromX: 350, fromY: 420, toX: 620, toY: 560, label: "马身椭圆"),
            endsStep: false
        ))
        #expect(StreamedPlanner.parseLine("drag 350,420 620,560 身体") == .action(
            .drag(fromX: 350, fromY: 420, toX: 620, toY: 560, label: "身体"),
            endsStep: false
        ))
        #expect(StreamedPlanner.parseLine("draw 320,520 440,420 580,440 650,360 马背与头") == .action(
            .drawPath(points: [
                NormalizedPoint(x: 320, y: 520),
                NormalizedPoint(x: 440, y: 420),
                NormalizedPoint(x: 580, y: 440),
                NormalizedPoint(x: 650, y: 360)
            ], label: "马背与头"),
            endsStep: false
        ))
        #expect(StreamedPlanner.parseLine("draw_path 100,200 300,400") == .action(
            .drawPath(points: [NormalizedPoint(x: 100, y: 200), NormalizedPoint(x: 300, y: 400)], label: ""),
            endsStep: false
        ))
        // Reject invalid coordinates or single-point paths.
        #expect(StreamedPlanner.parseLine("drag 350 420 1200 560 越界") == nil)
        #expect(StreamedPlanner.parseLine("draw 320,520 单点") == nil)
    }

    @Test func parsesP0HoverScrollAtClickVariantsAndReplace() {
        // hover / hover_at / move (all end step to reveal hover UI)
        #expect(StreamedPlanner.parseLine("hover #4 更多菜单") == .action(.hover(elementId: 4, x: nil, y: nil, label: "更多菜单"), endsStep: true))
        #expect(StreamedPlanner.parseLine("hover_at 320 180 头像") == .action(.hover(elementId: nil, x: 320, y: 180, label: "头像"), endsStep: true))
        #expect(StreamedPlanner.parseLine("move #7") == .action(.hover(elementId: 7, x: nil, y: nil, label: ""), endsStep: true))

        // targeted scroll_at (by coords, comma pair, or AX #id)
        #expect(StreamedPlanner.parseLine("scroll down 5 180 500") == .action(.scroll(direction: .down, amount: 5, x: 180, y: 500), endsStep: true))
        #expect(StreamedPlanner.parseLine("scroll_at up 4 180,500") == .action(.scroll(direction: .up, amount: 4, x: 180, y: 500), endsStep: true))
        #expect(StreamedPlanner.parseLine("scroll down 6 #12 侧边栏") == .action(.scrollElement(direction: .down, amount: 6, elementId: 12, label: "侧边栏"), endsStep: true))

        // triple_click, middle_click, modifier_click
        #expect(StreamedPlanner.parseLine("triple_click #2 段落") == .action(.tripleClick(elementId: 2, x: nil, y: nil, label: "段落"), endsStep: false))
        #expect(StreamedPlanner.parseLine("middle_click #5 链接") == .action(.middleClick(elementId: 5, x: nil, y: nil, label: "链接"), endsStep: true))
        #expect(StreamedPlanner.parseLine("mod_click cmd #5 链接") == .action(.modifierClick(modifiers: ["cmd"], elementId: 5, x: nil, y: nil, label: "链接"), endsStep: false))
        #expect(StreamedPlanner.parseLine("cmd_click 400 300 链接") == .action(.modifierClick(modifiers: ["cmd"], elementId: nil, x: 400, y: 300, label: "链接"), endsStep: false))
        #expect(StreamedPlanner.parseLine("mod_click shift+cmd #8 项目") == .action(.modifierClick(modifiers: ["shift", "cmd"], elementId: 8, x: nil, y: nil, label: "项目"), endsStep: false))

        // replace (clear before typing)
        #expect(StreamedPlanner.parseLine("replace #1 新搜索词") == .action(.replace(text: "新搜索词", elementId: 1, x: nil, y: nil, submit: false), endsStep: false))
        #expect(StreamedPlanner.parseLine("replace 替换当前焦点") == .action(.replace(text: "替换当前焦点", elementId: nil, x: nil, y: nil, submit: false), endsStep: false))

        // Chaining rules
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.replace(text: "abc", elementId: 1, x: nil, y: nil, submit: false)))
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.tripleClick(elementId: 2, x: nil, y: nil, label: "")))
        #expect(StreamedPlanner.isAllowedChainedFollowUp(.modifierClick(modifiers: ["cmd"], elementId: 3, x: nil, y: nil, label: "")))
        #expect(!StreamedPlanner.isAllowedChainedFollowUp(.hover(elementId: 1, x: nil, y: nil, label: "")))
    }

    @Test func parsesBrowserDefaultOperations() {
        #expect(StreamedPlanner.parseLine("back") == .action(.hotkey(key: "[", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("forward") == .action(.hotkey(key: "]", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("reload") == .action(.hotkey(key: "r", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("refresh") == .action(.hotkey(key: "r", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("new_tab") == .action(.hotkey(key: "t", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("close_tab") == .action(.hotkey(key: "w", modifiers: ["cmd"]), endsStep: true))
        #expect(StreamedPlanner.parseLine("select_all") == .action(.hotkey(key: "a", modifiers: ["cmd"]), endsStep: false))
        #expect(StreamedPlanner.parseLine("copy") == .action(.hotkey(key: "c", modifiers: ["cmd"]), endsStep: false))
        #expect(StreamedPlanner.parseLine("paste") == .action(.hotkey(key: "v", modifiers: ["cmd"]), endsStep: false))
    }

    @Test func parsesKeySequenceAndShellVerbs() {
        guard case .action(.keySequence(let strokes), true)? = StreamedPlanner.parseLine("keys up left down right x5") else {
            Issue.record("Expected keySequence")
            return
        }
        #expect(strokes.count == 20)
        #expect(strokes[0] == KeyStroke(key: "up", modifiers: []))
        #expect(strokes[3] == KeyStroke(key: "right", modifiers: []))
        #expect(strokes[19] == KeyStroke(key: "right", modifiers: []))

        #expect(StreamedPlanner.parseLine("shell ls -la ~/Desktop") == .action(.runShell(command: "ls -la ~/Desktop"), endsStep: true))
        #expect(StreamedPlanner.parseLine("run_shell echo hi") == .action(.runShell(command: "echo hi"), endsStep: true))
        #expect(SafetyPolicy.catastrophicShellReason("rm -rf /") != nil)
        #expect(SafetyPolicy.catastrophicShellReason("mv a.jpg trip-1.jpg") == nil)

        var guarder = LoopGuard()
        guarder.recordSubmittedText("trip-1.jpg", appName: "Finder", windowTitle: "photos")
        #expect(guarder.checkTypeText("trip-1.jpg", appName: "Finder", windowTitle: "photos") == .ok)
        guarder.recordSubmittedText("hello", appName: "WeChat", windowTitle: "Leo")
        if case .needsReflection = guarder.checkTypeText("hello", appName: "WeChat", windowTitle: "Leo") {
            // expected for messaging apps
        } else {
            Issue.record("Expected messaging app duplicate-send reflection")
        }
    }

    @Test func accumulatesMultilineAndSanitizesShellCommands() {
        // 1. Stray </br> and <br> stripped on single-line shell commands
        #expect(
            StreamedPlanner.parseLine("shell cd ~/Desktop/osd-compare/photos && pwd && ls -1</br>")
                == .action(.runShell(command: "cd ~/Desktop/osd-compare/photos && pwd && ls -1"), endsStep: true)
        )
        #expect(
            StreamedPlanner.sanitizeShellCommand("osascript -e 'tell application \"Reminders\" to activate'<br/>")
                == "osascript -e 'tell application \"Reminders\" to activate'"
        )
        #expect(
            StreamedPlanner.sanitizeShellCommand("cd dir</br>ls -1")
                == "cd dir\nls -1"
        )

        // 2. Multi-line heredoc (Python / AppleScript)
        var acc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell python3 - <<'EOF'")!
        #expect(acc.append(line: "import os") == .consumed)
        #expect(acc.append(line: "print('hello')") == .consumed)
        #expect(acc.append(line: "EOF") == .consumed)
        #expect(acc.finish() == "python3 - <<'EOF'\nimport os\nprint('hello')\nEOF")

        // 3. Multi-line unclosed double-quoted Python command
        var qAcc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell python3 -c \"")!
        #expect(qAcc.append(line: "import sys") == .consumed)
        #expect(qAcc.append(line: "print(123)") == .consumed)
        #expect(qAcc.append(line: "\"") == .consumed)
        #expect(qAcc.finish() == "python3 -c \"\nimport sys\nprint(123)\n\"")

        // 4. Trailing planner `done` is NOT glued onto a complete single-line shell command
        var doneAcc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell open -a Safari ~/Desktop/fish.html")!
        #expect(doneAcc.append(line: "done 已打开 Safari") == .finished(command: "open -a Safari ~/Desktop/fish.html"))

        // 5. Shell `for ...; do ...; done` keeps bare `done` inside the script
        var loopAcc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell for f in *.jpg; do")!
        #expect(loopAcc.append(line: "  echo \"$f\"") == .consumed)
        #expect(loopAcc.append(line: "done") == .consumed)
        #expect(loopAcc.finish() == "for f in *.jpg; do\n  echo \"$f\"\ndone")

        // 6. Legitimate `<br>` inside a heredoc HTML body is preserved
        var htmlAcc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell cat > fish.html <<'EOF'")!
        #expect(htmlAcc.append(line: "<h1>Fish</h1><br><p>Hi</p>") == .consumed)
        #expect(htmlAcc.append(line: "EOF") == .consumed)
        #expect(htmlAcc.finish() == "cat > fish.html <<'EOF'\n<h1>Fish</h1><br><p>Hi</p>\nEOF")

        // 7. Markdown fenced shell block
        var fenceAcc = StreamedPlanner.ShellAccumulator.tryStart(line: "shell")!
        #expect(fenceAcc.append(line: "```zsh") == .consumed)
        #expect(fenceAcc.append(line: "echo ok") == .consumed)
        #expect(fenceAcc.append(line: "```") == .finished(command: "echo ok"))

        // 8. Permission-dialog-blocked shell runs are skipped by LoopGuard so immediate retry after Allow succeeds
        let shellAct = AgentAction.runShell(command: "osascript -e 'tell application \"Reminders\" to activate'")
        #expect(LoopGuard.shouldRecordExecution(action: shellAct, shellOutput: "exit=blocked_by_permission_dialog | stderr=...") == false)
        #expect(LoopGuard.shouldRecordExecution(action: shellAct, shellOutput: "exit=0") == true)
        #expect(LoopGuard.shouldRecordExecution(action: shellAct, shellOutput: "exit=1 | stderr=syntax error") == true)
    }

    @Test func buildsStreamingPayloadWithDisabledThinking() throws {
        let input = StepInput(
            goal: "搜索 SGLang",
            mode: .act,
            appName: "Safari",
            windowTitle: "Start Page",
            elements: [WindowElement(id: 1, role: "AXTextField", title: "搜索框", x: 300, y: 40, width: 400, height: 30)],
            history: [],
            jpeg: Data([0xFF, 0xD8, 0xFF])
        )
        let data = try StreamedPlanner.buildStreamPayload(input: input, allowRethink: true)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["stream"] as? Bool == true)
        #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
        #expect(json["max_tokens"] as? Int == 900)
        #expect(json["tools"] == nil)
    }
}
