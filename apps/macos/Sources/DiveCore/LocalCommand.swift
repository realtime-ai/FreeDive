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
        let stripped = raw
            .lowercased()
            .filter { !$0.isWhitespace && !$0.isPunctuation }
        guard !stripped.isEmpty else { return false }

        let directStops: Set<String> = [
            "停止", "停止操作", "停止任务", "停止执行", "停止桌面任务",
            "取消", "取消操作", "取消任务", "终止任务", "中止任务",
            "停", "停下", "停一下", "先停", "先停止", "先停一下",
            "停掉任务", "停掉操作", "暂停操作", "别操作", "别操作了",
            "不要操作", "不要操作了", "stop", "cancel",
        ]
        if directStops.contains(stripped) { return true }

        let leadPrefixes = [
            "呃", "嗯", "啊", "哦", "噢", "哎", "诶", "喂",
            "那个", "这个", "好吧", "好了", "好", "那",
            "麻烦你", "请", "帮我", "给我", "替我",
            "先", "赶紧", "赶快", "马上", "立刻", "立即", "现在", "快点", "快",
        ]
        let tailSuffixes = ["一下子", "一下", "吧", "了", "啊", "呀", "哦", "哈", "啦", "呢", "掉"]

        var core = stripped
        var changed = true
        while changed && !core.isEmpty {
            changed = false
            for prefix in leadPrefixes where core.hasPrefix(prefix) && core.count > prefix.count {
                core = String(core.dropFirst(prefix.count))
                changed = true
                break
            }
            for suffix in tailSuffixes where core.hasSuffix(suffix) && core.count > suffix.count {
                core = String(core.dropLast(suffix.count))
                changed = true
                break
            }
        }
        if directStops.contains(core) { return true }

        let explicitObjectFirst: Set<String> = [
            "把任务停", "把当前任务停", "把任务取消", "把当前任务取消",
            "把操作停", "把当前操作停", "把操作取消", "把当前操作取消",
            "把桌面任务停", "把桌面任务取消",
        ]
        return explicitObjectFirst.contains(core)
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
