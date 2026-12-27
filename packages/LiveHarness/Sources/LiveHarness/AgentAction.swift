import Foundation

public struct Failure: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { self.errorDescription = message }
}

public struct UserInterruption: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { self.errorDescription = message }
}

public enum AgentMode: String, CaseIterable, Codable, Sendable {
    case act = "帮我执行"
    case guide = "屏幕指引"
}

public enum DecisionMode: String, CaseIterable, Codable, Sendable {
    case automatic = "快决策·自动重试"
    case fast = "极速直出"
}

public enum DecisionPath: String, Codable, Sendable {
    case local = "本地直达"
    case fast = "快决策"
    case streamedFast = "流式快决策"
    case fastRetry = "快重试"
    case asyncReflect = "后台校验"
}

public enum ReflectMode: String, CaseIterable, Codable, Sendable {
    case onDemand = "按需异步"
    case always = "每步复盘"
    case off = "关闭"
}

public enum ScrollDirection: String, Codable, Sendable {
    case up, down, left, right
}

/// Interactive element extracted from the target window's Accessibility tree,
/// normalized to a 0...1000 grid relative to the captured frame.
public struct WindowElement: Codable, Equatable, Sendable {
    public let id: Int
    public let role: String
    public let title: String
    public let value: String
    public let enabled: Bool
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(id: Int, role: String, title: String, value: String = "",
                enabled: Bool = true, x: Int, y: Int, width: Int, height: Int) {
        self.id = id
        self.role = role
        self.title = title
        self.value = value
        self.enabled = enabled
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var centerX: Int { min(1000, max(0, x + width / 2)) }
    public var centerY: Int { min(1000, max(0, y + height / 2)) }

    /// Compact line sent to the model: `[id] Role 名称 =值 cx,cy`. Width/height stay local (snapping and
    /// marks keep the full geometry) and long titles are clipped, since they are the bulk of prompt tokens.
    public var promptLine: String {
        var parts = ["[\(id)]", role.hasPrefix("AX") ? String(role.dropFirst(2)) : role]
        if !title.isEmpty { parts.append(Self.clip(title, 24)) }
        if !value.isEmpty { parts.append("=" + Self.clip(value, 32)) }
        parts.append("\(centerX),\(centerY)")
        if !enabled { parts.append("禁用") }
        return parts.joined(separator: " ")
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    public var summaryLine: String {
        var parts = ["[\(id)]", role]
        if !title.isEmpty { parts.append("\"\(title)\"") }
        if !value.isEmpty { parts.append("=\(value)") }
        parts.append("(\(centerX),\(centerY) \(width)x\(height))")
        if !enabled { parts.append("禁用") }
        return parts.joined(separator: " ")
    }
}

public struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

public struct KeyStroke: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public let modifiers: [String]

    public init(key: String, modifiers: [String] = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public var label: String {
        (modifiers + [key]).joined(separator: "+")
    }
}

public enum AgentAction: Equatable, Sendable {
    case click(elementId: Int?, x: Int?, y: Int?, label: String)
    case doubleClick(elementId: Int?, x: Int?, y: Int?, label: String)
    case tripleClick(elementId: Int?, x: Int?, y: Int?, label: String)
    case rightClick(elementId: Int?, x: Int?, y: Int?, label: String)
    case middleClick(elementId: Int?, x: Int?, y: Int?, label: String)
    case modifierClick(modifiers: [String], elementId: Int?, x: Int?, y: Int?, label: String)
    case hover(elementId: Int?, x: Int?, y: Int?, label: String)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int, label: String)
    case drawPath(points: [NormalizedPoint], label: String)
    case type(text: String, elementId: Int?, x: Int?, y: Int?, submit: Bool)
    case replace(text: String, elementId: Int?, x: Int?, y: Int?, submit: Bool)
    case hotkey(key: String, modifiers: [String])
    case keySequence(strokes: [KeyStroke])
    case scroll(direction: ScrollDirection, amount: Int, x: Int?, y: Int?)
    case scrollElement(direction: ScrollDirection, amount: Int, elementId: Int, label: String)
    case openApp(name: String)
    case openURL(URL)
    case runShell(command: String)
    case switchDisplay(index: Int)
    case point(elementId: Int?, x: Int?, y: Int?, instruction: String)
    case wait(ms: Int, reason: String)
    case done(summary: String)
    case fail(reason: String)

    public var isShellCommand: Bool {
        if case .runShell = self { return true }
        return false
    }

    public var isCanvasStroke: Bool {
        switch self {
        case .drag, .drawPath: return true
        default: return false
        }
    }

    public var isScroll: Bool {
        switch self {
        case .scroll, .scrollElement: return true
        default: return false
        }
    }

    public var shortDescription: String {
        switch self {
        case .click(let id, let x, let y, let label):
            if !label.isEmpty { return "点击「\(label)」" }
            if let id { return "点击控件 [\(id)]" }
            return "点击 (\(x ?? 0), \(y ?? 0))"
        case .doubleClick(let id, let x, let y, let label):
            if !label.isEmpty { return "双击「\(label)」" }
            if let id { return "双击控件 [\(id)]" }
            return "双击 (\(x ?? 0), \(y ?? 0))"
        case .tripleClick(let id, let x, let y, let label):
            if !label.isEmpty { return "三击「\(label)」" }
            if let id { return "三击控件 [\(id)]" }
            return "三击 (\(x ?? 0), \(y ?? 0))"
        case .rightClick(let id, let x, let y, let label):
            if !label.isEmpty { return "右键「\(label)」" }
            if let id { return "右键控件 [\(id)]" }
            return "右键 (\(x ?? 0), \(y ?? 0))"
        case .middleClick(let id, let x, let y, let label):
            if !label.isEmpty { return "中键「\(label)」" }
            if let id { return "中键控件 [\(id)]" }
            return "中键 (\(x ?? 0), \(y ?? 0))"
        case .modifierClick(let mods, let id, let x, let y, let label):
            let prefix = mods.joined(separator: "+") + "+点击"
            if !label.isEmpty { return "\(prefix)「\(label)」" }
            if let id { return "\(prefix)控件 [\(id)]" }
            return "\(prefix) (\(x ?? 0), \(y ?? 0))"
        case .hover(let id, let x, let y, let label):
            if !label.isEmpty { return "悬停「\(label)」" }
            if let id { return "悬停控件 [\(id)]" }
            return "悬停 (\(x ?? 0), \(y ?? 0))"
        case .drag(let fx, let fy, let tx, let ty, let label):
            if !label.isEmpty { return "拖拽「\(label)」" }
            return "拖拽 (\(fx),\(fy))→(\(tx),\(ty))"
        case .drawPath(let points, let label):
            if !label.isEmpty { return "绘制「\(label)」" }
            return "绘制轨迹(\(points.count)点)"
        case .type(let text, _, _, _, let submit):
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            return "输入「\(preview)」" + (submit ? "并回车" : "")
        case .replace(let text, _, _, _, let submit):
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            return "替换为「\(preview)」" + (submit ? "并回车" : "")
        case .hotkey(let key, let modifiers):
            let combo = (modifiers + [key]).joined(separator: "+")
            return "快捷键 \(combo)"
        case .keySequence(let strokes):
            let preview = strokes.prefix(6).map(\.label).joined(separator: " ")
            return strokes.count > 6 ? "连按按键(\(strokes.count)次): \(preview)…" : "连按按键 \(preview)"
        case .scroll(let direction, _, let x, let y):
            let map: [ScrollDirection: String] = [.up: "向上", .down: "向下", .left: "向左", .right: "向右"]
            if let x, let y { return "在(\(x),\(y))\(map[direction] ?? "")滚动" }
            return "\(map[direction] ?? "")滚动"
        case .scrollElement(let direction, _, let id, let label):
            let map: [ScrollDirection: String] = [.up: "向上", .down: "向下", .left: "向左", .right: "向右"]
            let target = label.isEmpty ? "控件 [\(id)]" : "「\(label)」"
            return "在\(target)\(map[direction] ?? "")滚动"
        case .openApp(let name):
            return "打开应用「\(name)」"
        case .openURL(let url):
            return "访问 \(url.host ?? url.absoluteString)"
        case .runShell(let cmd):
            let preview = cmd.count > 48 ? String(cmd.prefix(48)) + "…" : cmd
            return "执行命令「\(preview)」"
        case .switchDisplay(let index):
            return "切换到屏幕 \(index)"
        case .point(_, _, _, let instruction):
            return instruction.isEmpty ? "指向目标位置" : instruction
        case .wait(let ms, let reason):
            return reason.isEmpty ? "等待 \(ms) ms" : reason
        case .done(let summary):
            return summary.isEmpty ? "任务完成" : summary
        case .fail(let reason):
            return reason.isEmpty ? "无法继续执行" : reason
        }
    }

    /// Stable action key used by LoopGuard to detect repeated stagnant actions.
    public var fingerprint: String {
        switch self {
        case .click(let id, let x, let y, _): return "click:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .doubleClick(let id, let x, let y, _): return "dbl:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .tripleClick(let id, let x, let y, _): return "tpl:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .rightClick(let id, let x, let y, _): return "rclick:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .middleClick(let id, let x, let y, _): return "mclick:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .modifierClick(let mods, let id, let x, let y, _):
            return "modclick:\(mods.sorted().joined(separator: "+")):\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .hover(let id, let x, let y, _): return "hover:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .drag(let fx, let fy, let tx, let ty, _): return "drag:\(fx):\(fy):\(tx):\(ty)"
        case .drawPath(let pts, _):
            let encoded = pts.map { "\($0.x),\($0.y)" }.joined(separator: ";")
            return "draw:\(encoded)"
        case .type(let text, let id, let x, let y, let submit): return "type:\(id ?? -1):\(x ?? -1):\(y ?? -1):\(submit):\(text)"
        case .replace(let text, let id, let x, let y, let submit): return "replace:\(id ?? -1):\(x ?? -1):\(y ?? -1):\(submit):\(text)"
        case .hotkey(let key, let mods): return "key:\(mods.sorted().joined(separator: "+"))+\(key.lowercased())"
        case .keySequence(let strokes): return "keys:" + strokes.map(\.label).joined(separator: ",")
        case .scroll(let dir, let amt, let x, let y): return "scroll:\(dir.rawValue):\(amt):\(x ?? -1):\(y ?? -1)"
        case .scrollElement(let dir, let amt, let id, _): return "scrollel:\(dir.rawValue):\(amt):\(id)"
        case .openApp(let name): return "app:\(name.lowercased())"
        case .openURL(let url): return "url:\(url.absoluteString)"
        case .runShell(let cmd): return "shell:\(cmd)"
        case .switchDisplay(let index): return "display:\(index)"
        case .point(let id, let x, let y, _): return "point:\(id ?? -1):\(x ?? -1):\(y ?? -1)"
        case .wait(let ms, _): return "wait:\(ms)"
        case .done: return "done"
        case .fail: return "fail"
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .done, .fail: return true
        default: return false
        }
    }
}

extension AgentAction {
    /// `#id` commands omit the control name to save output tokens; restore it from the AX list
    /// so history, overlays and logs still read 「点击「Post」」.
    public func filledLabel(_ title: (Int) -> String?) -> AgentAction {
        func fill(_ id: Int, _ label: String) -> String { label.isEmpty ? (title(id) ?? "") : label }
        switch self {
        case .click(let id?, let x, let y, let label):
            return .click(elementId: id, x: x, y: y, label: fill(id, label))
        case .doubleClick(let id?, let x, let y, let label):
            return .doubleClick(elementId: id, x: x, y: y, label: fill(id, label))
        case .tripleClick(let id?, let x, let y, let label):
            return .tripleClick(elementId: id, x: x, y: y, label: fill(id, label))
        case .rightClick(let id?, let x, let y, let label):
            return .rightClick(elementId: id, x: x, y: y, label: fill(id, label))
        case .middleClick(let id?, let x, let y, let label):
            return .middleClick(elementId: id, x: x, y: y, label: fill(id, label))
        case .modifierClick(let mods, let id?, let x, let y, let label):
            return .modifierClick(modifiers: mods, elementId: id, x: x, y: y, label: fill(id, label))
        case .hover(let id?, let x, let y, let label):
            return .hover(elementId: id, x: x, y: y, label: fill(id, label))
        case .scrollElement(let dir, let amt, let id, let label):
            return .scrollElement(direction: dir, amount: amt, elementId: id, label: fill(id, label))
        case .point(let id?, let x, let y, let instruction):
            return .point(elementId: id, x: x, y: y, instruction: fill(id, instruction))
        default:
            return self
        }
    }

    public var requestedElementID: Int? {
        switch self {
        case .click(let id, _, _, _), .rightClick(let id, _, _, _), .doubleClick(let id, _, _, _),
             .tripleClick(let id, _, _, _), .middleClick(let id, _, _, _),
             .modifierClick(_, let id, _, _, _), .hover(let id, _, _, _),
             .point(let id, _, _, _), .type(_, let id, _, _, _), .replace(_, let id, _, _, _):
            return id
        case .scrollElement(_, _, let id, _):
            return id
        default:
            return nil
        }
    }
}
