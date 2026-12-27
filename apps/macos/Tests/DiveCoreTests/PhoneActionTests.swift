import CoreGraphics
import Foundation
import Testing
@testable import DiveCore

struct PhoneActionTests {
    private func screen(_ words: String...) -> PhoneScreenText {
        PhoneScreenText(words.enumerated().map { index, text in
            PhoneTextLine(text: text, box: CGRect(x: 0.4, y: 0.1 + Double(index) * 0.1, width: 0.2, height: 0.04))
        })
    }

    private func actions(_ answer: String) -> [PhoneAction] { PhonePlan.parse(answer).actions }

    // MARK: Reading the answer

    @Test func testAnAnswer() {
        let plan = PhonePlan.parse("think 在主屏幕，先打开设置\nopen 设置")
        #expect(plan.thought == "在主屏幕，先打开设置")
        #expect(plan.actions == [.open("设置")])
    }

    @Test func testEveryAction() {
        let cases: [(String, PhoneAction)] = [
            ("tap #3", .tap(.line(3))),
            ("tap 500 250", .tap(.point(CGPoint(x: 0.5, y: 0.25)))),
            ("TAP 500, 250", .tap(.point(CGPoint(x: 0.5, y: 0.25)))),
            ("long_press #1", .longPress(.line(1))),
            ("double_tap #1", .doubleTap(.line(1))),
            ("swipe up", .swipe(.up, at: nil)),
            ("swipe left #2", .swipe(.left, at: .line(2))),
            ("drag 100 200 300 400", .drag(from: CGPoint(x: 0.1, y: 0.2), to: CGPoint(x: 0.3, y: 0.4))),
            (#"type "你好\n再见""#, .type("你好\n再见")),
            ("enter", .enter),
            ("delete 5", .delete(5)),
            ("delete 900", .delete(100)),
            ("home", .home),
            ("back", .back),
            ("app_switcher", .appSwitcher),
            ("wait 99999", .wait(ms: 10_000)),
            (#"point #2 "点通用""#, .point(.line(2), "点通用")),
            (#"point 500 250 "点这里""#, .point(.point(CGPoint(x: 0.5, y: 0.25)), "点这里")),
            (#"handover "请输入密码""#, .handOver("请输入密码")),
            (#"done "已打开""#, .done("已打开")),
            ("fail 没有网络", .fail("没有网络")),
        ]
        for (line, wanted) in cases { #expect(actions(line) == [wanted], "\(line)") }
        for line in ["tap", "tap #0", "tap 1200 3", "swipe", "drag 1 2 3", "type \"\"", "随便说说", ""] {
            #expect(actions(line) == [], "\(line)")
        }
    }

    @Test func testOnlyTypingGoesOnWithoutANewLook() {
        #expect(actions("tap #1\ntype \"a\"\nenter\ntap #2") == [.tap(.line(1)), .type("a"), .enter])
        #expect(actions("tap #1\ntap #2") == [.tap(.line(1))])
        #expect(actions("swipe up\ntype \"a\"") == [.swipe(.up, at: nil)])
        #expect(actions("done \"好\"\ntap #1") == [.done("好")])
        #expect(actions("tap #1\n点击发送\nenter") == [.tap(.line(1))], "a gap in the chain ends it")
    }

    // MARK: Reaching the phone

    @Test func testATapGoesToTheMiddleOfTheWords() throws {
        let screen = screen("设置", "通用")
        guard case .tap(let x, let y)? = PhoneAction.tap(.line(2)).input(on: screen) else { Issue.record("no tap"); return }
        #expect(abs(x - 0.5) <= 1e-9)
        #expect(abs(y - 0.22) <= 1e-9)
        #expect(PhoneAction.tap(.line(9)).input(on: screen) == nil)
    }

    @Test func testSwipesStayOffTheEdges() {
        for direction in [PhoneAction.Direction.up, .down, .left, .right] {
            for place in [CGPoint(x: 0.5, y: 0.02), CGPoint(x: 0.5, y: 0.98), CGPoint(x: 0.02, y: 0.5)] {
                guard case .swipe(let fromX, let fromY, let toX, let toY, _)?
                        = PhoneAction.swipe(direction, at: .point(place)).input(on: screen()) else { Issue.record("no swipe"); return }
                let along = direction == .up || direction == .down ? [fromY, toY] : [fromX, toX]
                for value in along { #expect((0.0999...0.9001).contains(value), "\(direction) \(value)") }
                #expect(abs(along[0] - along[1]) > 0.4)
            }
        }
    }

    @Test func testTheHistoryDoesNotRepeatWhatWasTyped() {
        #expect(!PhoneAction.type("秘密内容").summary(on: screen()).contains("秘密"))
    }

    // MARK: Words

    @Test func testWordsAreNumberedAsTheyAreRead() {
        let text = PhoneScreenText([
            PhoneTextLine(text: "右", box: CGRect(x: 0.6, y: 0.101, width: 0.1, height: 0.04)),
            PhoneTextLine(text: "下", box: CGRect(x: 0.1, y: 0.5, width: 0.1, height: 0.04)),
            PhoneTextLine(text: "左", box: CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.04)),
        ])
        #expect(text.lines.map(\.text) == ["左", "右", "下"])
        #expect(text.prompt.hasPrefix("#1 \"左\" (150,120)"))
        #expect(text.line(at: CGPoint(x: 0.12, y: 0.51))?.text == "下")
        #expect(text.line(at: CGPoint(x: 0.5, y: 0.8)) == nil)
    }

    @Test func testTheSameWordsTwiceAreNoPlace() {
        #expect(screen("删除", "删除").find("删除") == nil)
        #expect(screen("Send", "x").find("send")?.text == "Send")
    }

    // MARK: Risk

    private func risk(_ line: Int, _ words: String...) -> PhoneRisk? {
        PhoneRisk.of(.tap(.line(line)), on: PhoneScreenText(words.enumerated().map { index, text in
            PhoneTextLine(text: text, box: CGRect(x: 0.4, y: 0.1 + Double(index) * 0.1, width: 0.2, height: 0.04))
        }))
    }

    @Test func testWhatNeedsAYes() {
        #expect(risk(1, "立即支付 ¥12") == .payment("立即支付 ¥12"))
        #expect(risk(1, "删除") == .deletion("删除"))
        #expect(risk(1, "发送") == .send("发送"))
        #expect(risk(1, "Post") == .send("Post"))
        #expect(risk(2, "要删除这张照片吗？", "确定") == .deletion("确定（删除）"))
        #expect(risk(2, "向张三转账", "确认") == .payment("确认（转账）"))
    }

    @Test func testWhatDoesNot() {
        #expect(risk(1, "设置") == nil)
        #expect(risk(1, "Postcode") == nil)
        #expect(risk(1, "如何在 iPhone 上找回不小心删除的照片和视频教程") == nil)
        #expect(risk(2, "欢迎使用", "确定") == nil)
        #expect(PhoneRisk.of(.swipe(.up, at: nil), on: screen("支付")) == nil)
        #expect(PhoneRisk.of(.type("你好"), on: screen("微信")) == nil)
    }

    @Test func testSecretsAreForThePerson() throws {
        for words in ["请输入密码", "短信验证码", "Enter Passcode"] {
            for action in [PhoneAction.type("1234"), .enter] {
                let risk = try #require(PhoneRisk.of(action, on: screen(words)))
                #expect(risk.isForPerson, "\(words)")
            }
        }
    }

    @Test func testReturnSendsUnlessItSearches() {
        #expect(PhoneRisk.of(.enter, on: screen("张三", "你好")) == .send("回车"))
        #expect(PhoneRisk.of(.enter, on: screen("搜索", "取消")) == nil)
    }

    @Test func testAPointIsCheckedByTheWordsUnderIt() {
        let action = PhoneAction.tap(.point(CGPoint(x: 0.41, y: 0.13)))
        #expect(PhoneRisk.of(action, on: screen("确认付款")) == .payment("确认付款"))
        let elsewhere = PhoneAction.tap(.point(CGPoint(x: 0.5, y: 0.8)))
        #expect(PhoneRisk.of(elsewhere, on: screen("确认付款")) != nil, "a button without words on a page that pays")
        #expect(PhoneRisk.of(elsewhere, on: screen("天气")) == nil)
    }

    @Test func testStreamBuilderMatchesBatchParserAndStopsOnNonTypingChain() {
        var builder = PhonePlan.StreamBuilder()
        #expect(builder.push(line: "think 点搜索并输入") == .thought("点搜索并输入"))
        #expect(builder.push(line: "tap #2") == .action(.tap(.line(2)), endsChain: false))
        #expect(builder.push(line: #"type "咖啡""#) == .action(.type("咖啡"), endsChain: false))
        #expect(builder.push(line: "enter") == .action(.enter, endsChain: false))
        #expect(builder.push(line: "tap #5") == .stopChain)
        #expect(builder.chainEnded)
        #expect(builder.plan == PhonePlan.parse("think 点搜索并输入\ntap #2\ntype \"咖啡\"\nenter\ntap #5"))

        var single = PhonePlan.StreamBuilder()
        #expect(single.push(line: "open 微信") == .action(.open("微信"), endsChain: true))
        #expect(single.chainEnded)
        #expect(single.push(line: "enter") == .ignore)
    }

    // MARK: Model

    @Test func testTheRequestHasTheScreenAndTheRules() throws {
        var thread = PhonePrompt.makeContextThread()
        thread.appendInstruction("打开设置")
        thread.appendScreenshot(jpeg: Data([1, 2, 3]))
        let data = try PhonePrompt.payload(thread: thread, guide: false)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["stream"] as? Bool == false)
        let messages = try #require(root["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let content = try #require(messages[0]["content"] as? String)
        #expect(content.contains("handover"))

        let streamData = try PhonePrompt.payload(thread: thread, guide: false, stream: true)
        let streamRoot = try #require(try JSONSerialization.jsonObject(with: streamData) as? [String: Any])
        #expect(streamRoot["stream"] as? Bool == true)
        let streamOpts = try #require(streamRoot["stream_options"] as? [String: Any])
        #expect(streamOpts["include_usage"] as? Bool == true)
        #expect(thread.limits.pruneHigh == PhonePrompt.contextLimits.pruneHigh)
    }

    @Test func testTheAnswerOfTheModel() throws {
        let data = Data(#"{"choices":[{"message":{"content":"home"}}],"usage":{"total_tokens":12}}"#.utf8)
        let answer = try PhonePrompt.answer(data)
        #expect(answer.text == "home")
        #expect(answer.tokens == 12)
        #expect(throws: (any Error).self) { try PhonePrompt.answer(Data("{}".utf8)) }
    }
}
