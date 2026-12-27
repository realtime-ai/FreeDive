import Foundation

/// Chooses and orders the accessibility controls shown to the model (`#id` list + screenshot badges).
///
/// In browsers the tab strip and toolbar are discovered first (they sit shallower than `AXWebArea`),
/// so with many open tabs they used to crowd out page buttons like X.com "Post". When web content is
/// present, page controls now outrank browser chrome. Controls matching the task text move to the front.
public enum ControlRanking {
    public struct Item: Equatable, Sendable {
        public let role: String
        public let title: String
        public let isFocused: Bool
        /// Descendant of an `AXWebArea` (page content rather than browser chrome).
        public let inWeb: Bool

        public init(role: String, title: String, isFocused: Bool = false, inWeb: Bool) {
            self.role = role
            self.title = title
            self.isFocused = isFocused
            self.inWeb = inWeb
        }
    }

    public static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]

    /// Browser toolbar controls still worth a slot next to page content (address bar is editable and kept anyway).
    public static let browserNavigationTitles: Set<String> = [
        "back", "forward", "reload", "stop", "后退", "前进", "重新加载", "重新载入", "刷新", "停止"
    ]

    /// Site footer links that are never the next step unless the task names them.
    static let footerTitles: Set<String> = [
        "terms", "terms of service", "privacy", "privacy policy", "cookies", "cookie policy",
        "accessibility", "ads info", "隐私政策", "用户协议", "服务条款", "法律声明"
    ]

    /// Cross-language synonyms so a Chinese goal ("发送帖子") still matches English labels ("Post").
    static let synonymGroups: [[String]] = [
        ["发帖", "帖子", "发布", "推文", "post", "tweet", "publish"],
        ["发送", "send", "提交", "submit"],
        ["回复", "reply", "评论", "comment"],
        ["搜索", "search", "查找", "find"],
        ["登录", "login", "log in", "sign in"],
        ["下一步", "next", "继续", "continue"],
        ["保存", "save"], ["删除", "delete"], ["关闭", "close"], ["设置", "settings"],
        ["分享", "share"], ["点赞", "like"], ["关注", "follow"], ["确定", "确认", "ok", "confirm"]
    ]

    static let stopWords: Set<String> = ["the", "and", "com", "www", "http", "https", "for", "with", "this", "that"]

    /// Browser tab-strip entries are `AXRadioButton`s outside the page.
    public static func isBrowserTab(_ item: Item) -> Bool {
        !item.inWeb && item.role == "AXRadioButton"
    }

    /// Lower-cased match terms from the goal / plan / hint, expanded with synonyms.
    public static func queryTerms(_ query: String) -> Set<String> {
        let lower = query.lowercased()
        var terms = Set(asciiWords(lower).filter { $0.count >= 3 && !stopWords.contains($0) })
        for group in synonymGroups where group.contains(where: { contains(lower, term: $0) }) {
            terms.formUnion(group)
        }
        return terms
    }

    /// Whether a control label is named by the task text (directly or through a synonym).
    public static func isRelevant(_ item: Item, terms: Set<String>, query: String) -> Bool {
        let title = item.title.trimmingCharacters(in: .whitespaces).lowercased()
        guard !title.isEmpty else { return false }
        if (2...12).contains(title.count), query.lowercased().contains(title) { return true }
        return terms.contains { contains(title, term: $0) }
    }

    /// Headings are not clickable (and a "Post" heading must not steal a named coordinate snap);
    /// footer links only matter when the task names them.
    static func isNoise(_ item: Item, relevant: Bool) -> Bool {
        if item.role == "AXHeading" { return true }
        let title = item.title.trimmingCharacters(in: .whitespaces).lowercased()
        return item.inWeb && !relevant && footerTitles.contains(title)
    }

    /// Returns indices into `items` in prompt order, at most `limit` long.
    /// Order: focused → editable → task-relevant → page controls → browser navigation → other chrome.
    /// Without web content every non-noise control stays in discovery order after the relevant ones.
    /// With web content, browser tabs are dropped (switching tabs is done via hotkeys / goto).
    public static func order(_ items: [Item], limit: Int, query: String = "") -> [Int] {
        guard limit > 0 else { return [] }
        let hasWeb = items.contains(where: \.inWeb)
        let terms = queryTerms(query)
        func rank(_ item: Item) -> Int? {
            let relevant = isRelevant(item, terms: terms, query: query)
            if isNoise(item, relevant: relevant) { return nil }
            if item.isFocused { return 0 }
            if editableRoles.contains(item.role) { return 1 }
            if hasWeb && isBrowserTab(item) { return nil }
            if relevant { return 2 }
            guard hasWeb else { return 3 }
            if item.inWeb { return 3 }
            let title = item.title.trimmingCharacters(in: .whitespaces).lowercased()
            return browserNavigationTitles.contains(title) ? 4 : 5
        }
        let ranked = items.indices.compactMap { i in rank(items[i]).map { (i, $0) } }
        // Stable: discovery order is preserved inside each rank.
        let sorted = ranked.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
        return sorted.prefix(limit).map(\.0)
    }

    private static func asciiWords(_ text: String) -> [String] {
        text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
    }

    /// ASCII terms match whole words ("post" ∈ "Post your reply", not "poster"); CJK terms match substrings.
    private static func contains(_ text: String, term: String) -> Bool {
        guard term.allSatisfy(\.isASCII) else { return text.contains(term) }
        if term.contains(" ") { return text.contains(term) }
        return asciiWords(text).contains(term)
    }
}
