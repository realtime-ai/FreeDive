import LiveHarness
import Foundation
import Testing
@testable import DiveCore

struct ControlRankingTests {
    /// Parses `<web|chrome> [n] <AXRole> "title" (...)` lines from a DIAG-format AX dump.
    private func loadDump(_ name: String) throws -> [ControlRanking.Item] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/ax-dumps/\(name)")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            guard !line.hasPrefix("#"), !line.isEmpty else { return nil }
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard parts.count >= 3 else { return nil }
            var title = ""
            if let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close {
                title = String(line[line.index(after: open)..<close])
            }
            return ControlRanking.Item(role: parts[2], title: title, inWeb: parts[0] == "web")
        }
    }

    /// Ordering before the fix: focused → editable → discovery order.
    private func legacyOrder(_ items: [ControlRanking.Item], limit: Int) -> [Int] {
        let idx = items.indices
        let ordered = idx.filter { items[$0].isFocused }
            + idx.filter { !items[$0].isFocused && ControlRanking.editableRoles.contains(items[$0].role) }
            + idx.filter { !items[$0].isFocused && !ControlRanking.editableRoles.contains(items[$0].role) }
        return Array(ordered.prefix(limit))
    }

    /// Page targets needed to post on X: left-nav Post, the composer, and its submit button.
    private func isPostTarget(_ item: ControlRanking.Item) -> Bool {
        item.inWeb && [("AXLink", "Post"), ("AXTextArea", "Post your reply"), ("AXButton", "Reply")]
            .contains { $0.0 == item.role && $0.1 == item.title }
    }

    @Test func fixtureReproducesMissingPostWithLegacyOrdering() throws {
        let items = try loadDump("chrome-many-tabs-x.txt")
        let picked = legacyOrder(items, limit: 80).map { items[$0] }
        // Only the composer survives (editable inputs were already prioritised); Post / Reply never got an #id.
        #expect(picked.filter(isPostTarget).map(\.title) == ["Post your reply"])
        #expect(picked.filter { ControlRanking.isBrowserTab($0) }.count >= 50)
    }

    @Test func pageControlsOutrankBrowserChromeWithManyTabs() throws {
        let items = try loadDump("chrome-many-tabs-x.txt")
        let picked = ControlRanking.order(items, limit: 80).map { items[$0] }
        #expect(picked.count == 80)
        #expect(picked.filter(isPostTarget).count == 3)
        // Editable inputs (address bar, search, reply composer) come first.
        #expect(picked.prefix(3).allSatisfy { ControlRanking.editableRoles.contains($0.role) })
        // Tab strip is dropped entirely.
        #expect(!picked.contains(where: ControlRanking.isBrowserTab))
        // Browser navigation stays available.
        let chromeTitles = picked.filter { !$0.inWeb }.map(\.title)
        for nav in ["Back", "Forward", "Reload"] { #expect(chromeTitles.contains(nav)) }
        // Other chrome (extensions, profile…) only fills slots left after every page control.
        guard let lastWeb = picked.lastIndex(where: { $0.inWeb }) else {
            Issue.record("Expected page controls in the ranking")
            return
        }
        let firstOtherChrome = picked.firstIndex {
            !$0.inWeb && !ControlRanking.editableRoles.contains($0.role)
                && !ControlRanking.browserNavigationTitles.contains($0.title.lowercased())
        }
        if let firstOtherChrome { #expect(firstOtherChrome > lastWeb) }
    }

    @Test func headingsAndFooterLinksAreDropped() throws {
        let items = try loadDump("chrome-many-tabs-x.txt")
        let picked = ControlRanking.order(items, limit: items.count).map { items[$0] }
        #expect(!picked.contains { $0.role == "AXHeading" })
        for footer in ["Terms", "Privacy", "Cookies", "Ads Info"] {
            #expect(!picked.contains { $0.title == footer })
        }
        #expect(picked.contains(where: isPostTarget))
    }

    @Test func taskRelevantControlsComeFirst() throws {
        let items = try loadDump("chrome-many-tabs-x.txt")
        let query = "打开 X.com  并发送帖子：hello world"
        let picked = ControlRanking.order(items, limit: items.count, query: query).map { items[$0] }
        let afterEditable = picked.drop { ControlRanking.editableRoles.contains($0.role) }
        // "帖子" → post: the left-nav Post link is the first non-input control.
        #expect(afterEditable.first?.role == "AXLink")
        #expect(afterEditable.first?.title == "Post")
        // A footer link named by the task is kept.
        let named = ControlRanking.order(items, limit: items.count, query: "打开 Privacy 页面").map { items[$0] }
        #expect(named.contains { $0.title == "Privacy" })
    }

    @Test func queryTermsUseSynonymsAndWholeWords() {
        let terms = ControlRanking.queryTerms("发送帖子：hello world")
        #expect(terms.isSuperset(of: ["post", "send", "hello", "world"]))
        let poster = ControlRanking.Item(role: "AXLink", title: "Poster gallery", inWeb: true)
        let reply = ControlRanking.Item(role: "AXTextArea", title: "Post your reply", inWeb: true)
        #expect(!ControlRanking.isRelevant(poster, terms: terms, query: "发送帖子"))
        #expect(ControlRanking.isRelevant(reply, terms: terms, query: "发送帖子"))
    }

    @Test func nativeAppsKeepDiscoveryOrderIncludingRadioButtons() {
        // System Settings style window: no web content, radio buttons are real choices.
        let items = [
            ControlRanking.Item(role: "AXRadioButton", title: "Light", inWeb: false),
            ControlRanking.Item(role: "AXButton", title: "OK", inWeb: false),
            ControlRanking.Item(role: "AXTextField", title: "Name", inWeb: false),
            ControlRanking.Item(role: "AXRadioButton", title: "Dark", isFocused: true, inWeb: false)
        ]
        #expect(ControlRanking.order(items, limit: 10) == [3, 2, 0, 1])
        #expect(ControlRanking.order(items, limit: 2) == [3, 2])
    }

    @Test func loopGuardKeysRepeatsOnLastSignificantFrame() {
        var guardState = LoopGuard(maxReflections: 3)
        let missedPost = AgentAction.click(elementId: nil, x: 222, y: 680, label: "Post")

        // Step 3 of the failed X run: revision 4, hash A.
        guardState.observeFrame(revision: 4, screenHash: 0xA)
        #expect(guardState.checkBeforeExecute(screenHash: 0xA, action: missedPost) == .ok)
        guardState.recordExecuted(screenHash: 0xA, action: missedPost)

        // Step 4: focus ring redraw changed the hash but not the revision -> same screen, repeat detected.
        guardState.observeFrame(revision: 4, screenHash: 0xB)
        guard case .needsReflection = guardState.checkBeforeExecute(screenHash: 0xB, action: missedPost) else {
            Issue.record("Expected the repeated missed click to be caught despite hash jitter")
            return
        }

        // A significant change (new revision) re-anchors: the same click on a new screen is fine.
        guardState.observeFrame(revision: 5, screenHash: 0xC)
        #expect(guardState.checkBeforeExecute(screenHash: 0xC, action: missedPost) == .ok)
    }

    @Test func loopGuardResetAnchorAfterCaptureRestart() {
        var guardState = LoopGuard(maxReflections: 3)
        let click = AgentAction.click(elementId: 2, x: nil, y: nil, label: "Next")
        guardState.observeFrame(revision: 1, screenHash: 0xA)
        guardState.recordExecuted(screenHash: 0xA, action: click)
        // New display stream restarts revisions at 1; without a reset the old anchor would be reused.
        guardState.resetFrameAnchor()
        guardState.observeFrame(revision: 1, screenHash: 0xD)
        #expect(guardState.checkBeforeExecute(screenHash: 0xD, action: click) == .ok)
    }
}
