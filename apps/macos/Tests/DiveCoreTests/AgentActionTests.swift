import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct AgentActionTests {
    @Test func localShortcutsRecognized() {
        #expect(LocalCommand.parse("打开 Safari") == .openApp(name: "Safari"))
        #expect(LocalCommand.parse("请帮我打开访达") == .openApp(name: "Finder"))
        #expect(LocalCommand.parse("访问 developer.apple.com") == .openURL(URL(string: "https://developer.apple.com")!))
        #expect(LocalCommand.parse("打开百度") == .openURL(URL(string: "https://www.baidu.com")!))
        #expect(LocalCommand.isStop("停止操作"))
        #expect(LocalCommand.isStop("STOP"))
        #expect(LocalCommand.isStop("先停止。"))
        #expect(LocalCommand.isStop("先停止操作。"))
        #expect(LocalCommand.isStop("呃，停止操作。"))
        #expect(LocalCommand.isStop("帮我停止任务吧"))
        #expect(LocalCommand.isStop("把当前任务停掉"))
        #expect(!LocalCommand.isStop("不要打开日历"))
        #expect(!LocalCommand.isStop("关闭窗口"))
        #expect(!LocalCommand.isStop("停止播放音乐"))
        #expect(!LocalCommand.isStop("帮我打开计算器"))
    }

    @Test func multiStepOrComplexGoesToModel() {
        #expect(LocalCommand.parse("打开 Safari，搜索 Swift 并发") == nil)
        #expect(LocalCommand.parse("帮我点右上角关闭按钮") == nil)
        #expect(LocalCommand.parse("打开 file:///etc/passwd") == nil)
        #expect(LocalCommand.parse("访问 javascript:alert(1)") == nil)
    }

    @Test func urlValidationRejectsUnsafeSchemes() {
        #expect(LocalCommand.validatedWebURL("https://github.com/MiG-NJU/MiniSkydive") != nil)
        #expect(LocalCommand.validatedWebURL("example.com/docs")?.absoluteString == "https://example.com/docs")
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "https://user:pass@example.com", "https://localhost", "https://bad host.com"] {
            #expect(LocalCommand.validatedWebURL(bad) == nil)
        }
    }

    @Test func elementSummaryFormatting() {
        let el = WindowElement(id: 3, role: "AXButton", title: "搜索", value: "", enabled: true, x: 400, y: 100, width: 80, height: 40)
        #expect(el.centerX == 440)
        #expect(el.centerY == 120)
        #expect(el.summaryLine.contains("[3]"))
        #expect(el.summaryLine.contains("搜索"))
        #expect(el.summaryLine.contains("440,120"))
    }

    @Test func promptLineIsCompact() {
        let el = WindowElement(id: 3, role: "AXButton", title: "搜索", value: "", enabled: true, x: 400, y: 100, width: 80, height: 40)
        #expect(el.promptLine == "[3] Button 搜索 440,120")
        let link = WindowElement(id: 27, role: "AXLink", title: "@yan5xu yan5xu Verified account @yan5xu Follows you",
                                 value: "x.com/home", enabled: false, x: 0, y: 0, width: 10, height: 10)
        #expect(link.promptLine == "[27] Link @yan5xu yan5xu Verified … =x.com/home 5,5 禁用")
    }

    @Test func credentialsStorePersistsSecurelyAndPrefersEnv() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ohmydive-cred-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("credentials.json")
        let store = CredentialsStore(fileURL: file)

        let empty = store.resolve(environment: [:])
        #expect(empty.key.isEmpty)
        #expect(empty.source == .none)

        try store.saveLocalKey("  demo-local-token  ")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let local = store.resolve(environment: [:])
        #expect(local.key == "demo-local-token")
        #expect(local.source == .localFile)

        let envOverride = store.resolve(environment: ["DEEPSEEK_API_KEY": "demo-env-token"])
        #expect(envOverride.key == "demo-env-token")
        #expect(envOverride.source == .environment)

        try store.clearLocalKey()
        #expect(store.resolve(environment: [:]).source == .none)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
