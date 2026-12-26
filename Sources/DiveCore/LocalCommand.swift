import LiveHarness
import Foundation

/// Instant zero-latency local command recognizer for trivial single-step OS requests.
/// Returns `nil` for anything requiring vision, reasoning, or multi-step desktop control.
public enum LocalCommand {
    public static func parse(_ raw: String) -> AgentAction? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.")))
        guard !input.isEmpty, input.count <= 200, !input.contains(where: \.isNewline) else { return nil }
        // Multi-step commands belong to the DeepSeek planner/actor loop.
        if input.contains("，") || input.contains(",") || input.contains("；") || input.contains(";") || input.contains("然后") || input.contains("并") {
            return nil
        }

        var cleaned = input
        for prefix in ["请帮我", "帮我", "请", "立刻", "马上"] where cleaned.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        let compact = cleaned.lowercased().replacingOccurrences(of: " ", with: "")

        // Direct app launch shortcuts
        let appAliases: [String: String] = [
            "打开safari": "Safari", "启动safari": "Safari", "打开浏览器": "Safari",
            "打开finder": "Finder", "打开访达": "Finder",
            "打开备忘录": "Notes", "打开notes": "Notes",
            "打开日历": "Calendar", "打开提醒事项": "Reminders",
            "打开计算器": "Calculator", "打开系统设置": "System Settings",
            "打开终端": "Terminal", "打开音乐": "Music", "打开邮件": "Mail"
        ]
        if let app = appAliases[compact] {
            return .openApp(name: app)
        }

        // Direct URL open shortcuts
        for prefix in ["打开网址", "访问", "前往", "打开"] where cleaned.hasPrefix(prefix) {
            var target = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if target == "百度" || target == "百度首页" { target = "https://www.baidu.com" }
            if target.contains("://") || (target.contains(".") && target.allSatisfy(\.isASCII)) {
                if let url = validatedWebURL(target) {
                    return .openURL(url)
                }
            }
        }
        return nil
    }

    public static func isStop(_ raw: String) -> Bool {
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
        return ["停止", "停止操作", "取消", "停", "stop"].contains(compact)
    }

    public static func validatedWebURL(_ raw: String) -> URL? {
        var address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.contains(where: \.isWhitespace), !address.contains("\\") else { return nil }
        if !address.contains("://") {
            guard address.allSatisfy(\.isASCII) else { return nil }
            address = "https://" + address
        }
        guard let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."),
              url.user == nil, url.password == nil, !host.contains(":") else {
            return nil
        }
        return url
    }
}
