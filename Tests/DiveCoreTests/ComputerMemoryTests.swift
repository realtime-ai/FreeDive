import Foundation
import Testing
@testable import DiveCore

struct ComputerMemoryTests {
    @Test func persistsDeduplicatesAndRedactsSecrets() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-mem-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("memory.jsonl")

        let sampleSecret = "sk" + "-" + String(repeating: "x", count: 32)
        let sampleBearer = String(repeating: "y", count: 32)
        let now = Date()
        let mem = ComputerMemory(storageURL: file, maxEntries: 50)
        #expect(mem.record(
            appName: "Safari",
            windowTitle: "API Console \(sampleSecret)",
            screenHash: 42,
            visibleText: "Bearer \(sampleBearer) 标题内容",
            at: now
        ))

        // Identical passive observation within 10s should be deduplicated
        #expect(!mem.record(
            appName: "Safari",
            windowTitle: "API Console \(sampleSecret)",
            screenHash: 42,
            visibleText: "Bearer \(sampleBearer) 标题内容",
            at: now.addingTimeInterval(3)
        ))
        #expect(mem.count == 1)

        // Reload from disk and verify redaction persisted
        let reloaded = ComputerMemory(storageURL: file, maxEntries: 50)
        #expect(reloaded.count == 1)
        let item = try #require(reloaded.recent(limit: 1).first)
        #expect(!item.windowTitle.contains("\(sampleSecret)"))
        #expect(item.windowTitle.contains("[REDACTED]"))
        #expect(!item.visibleText.contains(sampleBearer))
        #expect(item.visibleText.contains("[REDACTED]"))
    }

    @Test func recallsByChineseEnglishKeywordsAndTimeWindow() {
        let now = Date()
        let mem = ComputerMemory(storageURL: nil, maxEntries: 50)

        // Old entry (2 hours ago)
        mem.record(appName: "Safari", windowTitle: "旧的新闻网页", screenHash: 1, visibleText: "天气预报", at: now.addingTimeInterval(-7200))
        // Recent relevant entry (2 minutes ago)
        mem.record(appName: "Safari", windowTitle: "Swift Concurrency 文档", screenHash: 2, visibleText: "TaskGroup async await actor", goal: "查并发文档", actionSummary: "打开网页", at: now.addingTimeInterval(-120))
        // Unrelated recent entry (1 minute ago)
        mem.record(appName: "Notes", windowTitle: "购物清单", screenHash: 3, visibleText: "苹果 牛奶", at: now.addingTimeInterval(-60))

        // Query mentioning "刚才" restricts to last 15 min & prioritizes keyword match
        let recalled = mem.recall(query: "把刚才 Safari 看到的 Swift 并发文档总结一下", limit: 2, now: now)
        #expect(recalled.count == 2)
        #expect(recalled.first?.windowTitle.contains("Swift Concurrency") == true)
        #expect(!recalled.contains { $0.windowTitle.contains("旧的新闻") })

        let prompt = ComputerMemory.formatForPrompt(recalled)
        #expect(prompt.contains("Safari · Swift Concurrency"))
    }

    @Test func enforcesMaxEntriesAndClear() {
        let mem = ComputerMemory(storageURL: nil, maxEntries: 20)
        let base = Date()
        for i in 0..<30 {
            mem.record(appName: "App\(i)", windowTitle: "Win\(i)", screenHash: UInt64(i), visibleText: "Text \(i)", actionSummary: "Step \(i)", at: base.addingTimeInterval(Double(i)))
        }
        #expect(mem.count == 20)
        #expect(mem.recent(limit: 1).first?.appName == "App29")

        mem.clear()
        #expect(mem.count == 0)
    }
}
