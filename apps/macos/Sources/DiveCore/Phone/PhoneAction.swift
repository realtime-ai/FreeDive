import CoreGraphics
import Foundation

/// One thing the model wants done on the iPhone.
public enum PhoneAction: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        /// `#n` of the numbered words.
        case line(Int)
        /// 0...1 of the picture.
        case point(CGPoint)
    }

    public enum Direction: String, Sendable { case up, down, left, right }

    case tap(Target)
    case doubleTap(Target)
    case longPress(Target)
    /// Where the finger goes, not the content.
    case swipe(Direction, at: Target?)
    case drag(from: CGPoint, to: CGPoint)
    case type(String)
    case enter
    case delete(Int)
    case home
    case appSwitcher
    case back
    case open(String)
    case wait(ms: Int)
    /// Screen guidance: show the person where to tap.
    case point(Target, String)
    /// The person has to do this: a password, a code, Face ID.
    case handOver(String)
    case done(String)
    case fail(String)

    /// May follow another action without a new look: it goes to whatever has the cursor.
    var continuesTyping: Bool {
        switch self {
        case .type, .enter, .delete: return true
        default: return false
        }
    }

    public var endsTask: Bool {
        switch self {
        case .done, .fail: return true
        default: return false
        }
    }
}

/// The answer of the model: what it thinks, then what to do.
public struct PhonePlan: Equatable, Sendable {
    public static let longestChain = 4

    public let thought: String
    public let actions: [PhoneAction]

    public init(thought: String, actions: [PhoneAction]) {
        self.thought = thought
        self.actions = actions
    }

    /// Incremental parser shared by both batch (`PhonePlan.parse`) and SSE streaming execution,
    /// guaranteeing identical grammar and chaining boundaries.
    public struct StreamBuilder: Sendable {
        public enum Event: Equatable, Sendable {
            case thought(String)
            case action(PhoneAction, endsChain: Bool)
            case stopChain
            case ignore
        }

        public private(set) var thought = ""
        public private(set) var actions: [PhoneAction] = []
        public private(set) var chainEnded = false

        public init() {}

        public mutating func push(line raw: String) -> Event {
            guard !chainEnded else { return .ignore }
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("```") else { return .ignore }
            if let text = PhonePlan.after("think", line) {
                if thought.isEmpty {
                    thought = text
                    return .thought(text)
                }
                return .ignore
            }
            guard let action = PhonePlan.action(line) else {
                // What follows was meant for a screen that this line was to bring about.
                if !actions.isEmpty {
                    chainEnded = true
                    return .stopChain
                }
                return .ignore
            }
            // Every other action needs a look at what the last one did.
            if !actions.isEmpty, !action.continuesTyping {
                chainEnded = true
                return .stopChain
            }
            actions.append(action)
            let endsChain = actions.count == PhonePlan.longestChain
                || !(action.continuesTyping || PhonePlan.givesCursor(action))
            if endsChain { chainEnded = true }
            return .action(action, endsChain: endsChain)
        }

        public var plan: PhonePlan { PhonePlan(thought: thought, actions: actions) }
    }

    public static func parse(_ answer: String) -> PhonePlan {
        var builder = StreamBuilder()
        for raw in answer.components(separatedBy: .newlines) {
            _ = builder.push(line: raw)
            if builder.chainEnded { break }
        }
        return builder.plan
    }

    private static func givesCursor(_ action: PhoneAction) -> Bool {
        if case .tap = action { return true }
        return false
    }

    private static func after(_ verb: String, _ line: String) -> String? {
        guard line.lowercased().hasPrefix(verb) else { return nil }
        let rest = line.dropFirst(verb.count)
        guard let next = rest.first else { return "" }
        guard next == " " || next == ":" || next == "：" || next == "\t" else { return nil }
        return rest.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    static func action(_ line: String) -> PhoneAction? {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let verb = parts.first?.lowercased() else { return nil }
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch verb {
        case "tap": return target(rest).map { .tap($0.0) }
        case "double_tap": return target(rest).map { .doubleTap($0.0) }
        case "long_press": return target(rest).map { .longPress($0.0) }
        case "swipe":
            let words = rest.split(separator: " ", maxSplits: 1)
            guard let direction = words.first.flatMap({ PhoneAction.Direction(rawValue: $0.lowercased()) }) else { return nil }
            return .swipe(direction, at: words.count > 1 ? target(String(words[1]))?.0 : nil)
        case "drag":
            let numbers = rest.split { !($0.isNumber || $0 == "." || $0 == "-") }.compactMap { Double($0) }
            guard numbers.count == 4, let from = point(numbers[0], numbers[1]), let to = point(numbers[2], numbers[3])
            else { return nil }
            return .drag(from: from, to: to)
        case "type":
            let text = unquoted(rest)
            return text.isEmpty ? nil : .type(text)
        case "enter": return .enter
        case "delete": return .delete(min(100, max(1, Int(rest) ?? 1)))
        case "home": return .home
        case "app_switcher": return .appSwitcher
        case "back": return .back
        case "open":
            let name = unquoted(rest)
            return name.isEmpty ? nil : .open(name)
        case "wait": return .wait(ms: min(10_000, max(200, Int(rest) ?? 1000)))
        case "point": return target(rest).map { .point($0.0, unquoted($0.1)) }
        case "handover": return .handOver(unquoted(rest))
        case "done": return .done(unquoted(rest))
        case "fail": return .fail(unquoted(rest))
        default: return nil
        }
    }

    /// `#3 …` or `500 320 …`, and what stands behind it.
    private static func target(_ text: String) -> (PhoneAction.Target, String)? {
        if text.hasPrefix("#") {
            let digits = text.dropFirst().prefix { $0.isNumber }
            guard let number = Int(digits), number > 0 else { return nil }
            return (.line(number), text.dropFirst(1 + digits.count).trimmingCharacters(in: .whitespaces))
        }
        let words = text.split(maxSplits: 2, omittingEmptySubsequences: true) { $0 == " " || $0 == "," }
        guard words.count >= 2, let x = Double(words[0]), let y = Double(words[1]), let point = point(x, y) else { return nil }
        return (.point(point), words.count > 2 ? words[2].trimmingCharacters(in: .whitespaces) : "")
    }

    private static func point(_ x: Double, _ y: Double) -> CGPoint? {
        guard (0...1000).contains(x), (0...1000).contains(y) else { return nil }
        return CGPoint(x: x / 1000, y: y / 1000)
    }

    /// `\n` in a text is a new line.
    private static func unquoted(_ text: String) -> String {
        var text = text
        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") { text = String(text.dropFirst().dropLast()) }
        return text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\\"", with: "\"")
    }
}

// MARK: - What reaches the phone

extension PhoneAction {
    public enum Key {
        public static let enter = 0x28
        public static let delete = 0x2A
    }

    /// Where it lands. Nil: the number is none of this screen.
    public static func place(_ target: Target, on screen: PhoneScreenText) -> CGPoint? {
        switch target {
        case .line(let number): return screen.line(number)?.center
        case .point(let point): return point
        }
    }

    /// The words it is about, for the person and for the check before a risky step.
    public func label(on screen: PhoneScreenText) -> String {
        switch self {
        case .tap(let target), .doubleTap(let target), .longPress(let target), .point(let target, _):
            switch target {
            case .line(let number): return screen.line(number)?.text ?? ""
            case .point(let point): return screen.line(at: point)?.text ?? ""
            }
        default: return ""
        }
    }

    /// Nil for what is not a single input: opening an app, waiting, talking to the person, or a target that is gone.
    public func input(on screen: PhoneScreenText) -> PhoneInput? {
        switch self {
        case .tap(let target):
            return Self.place(target, on: screen).map { .tap(x: $0.x, y: $0.y) }
        case .doubleTap(let target):
            return Self.place(target, on: screen).map { .doubleTap(x: $0.x, y: $0.y) }
        case .longPress(let target):
            return Self.place(target, on: screen).map { .longPress(x: $0.x, y: $0.y) }
        case .swipe(let direction, let target):
            guard let target else { return Self.swipe(direction, CGPoint(x: 0.5, y: 0.5)) }
            return Self.place(target, on: screen).map { Self.swipe(direction, $0) }
        case .drag(let from, let to):
            return .swipe(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y, ms: 600)
        case .type(let text): return .text(text)
        case .enter: return .key(usage: Key.enter, times: 1)
        case .delete(let times): return .key(usage: Key.delete, times: times)
        case .home: return .button(.home)
        case .appSwitcher: return .button(.appSwitcher)
        // The gesture of iOS, which starts at the very edge.
        case .back: return .swipe(fromX: 0.002, fromY: 0.5, toX: 0.7, toY: 0.5, ms: 200)
        case .open, .wait, .point, .handOver, .done, .fail: return nil
        }
    }

    /// Stays off the edges, where iOS has gestures of its own.
    private static func swipe(_ direction: Direction, _ center: CGPoint) -> PhoneInput {
        let half = direction == .up || direction == .down ? 0.22 : 0.3
        func span(_ middle: Double) -> (Double, Double) {
            let middle = min(max(middle, 0.1 + half), 0.9 - half)
            return (middle - half, middle + half)
        }
        let (left, right) = span(center.x)
        let (top, bottom) = span(center.y)
        switch direction {
        case .up: return .swipe(fromX: center.x, fromY: bottom, toX: center.x, toY: top, ms: 240)
        case .down: return .swipe(fromX: center.x, fromY: top, toX: center.x, toY: bottom, ms: 240)
        case .left: return .swipe(fromX: right, fromY: center.y, toX: left, toY: center.y, ms: 220)
        case .right: return .swipe(fromX: left, fromY: center.y, toX: right, toY: center.y, ms: 220)
        }
    }

    /// For the panel and the history. Typed text is not repeated in full.
    public func summary(on screen: PhoneScreenText) -> String {
        let label = label(on: screen)
        let place = label.isEmpty ? "所选位置" : "「\(label.prefix(24))」"
        switch self {
        case .tap: return "轻点\(place)"
        case .doubleTap: return "双击\(place)"
        case .longPress: return "长按\(place)"
        case .swipe(let direction, _):
            let names: [Direction: String] = [.up: "上", .down: "下", .left: "左", .right: "右"]
            return "向\(names[direction] ?? "")滑动"
        case .drag: return "拖动"
        case .type(let text): return "输入文字（\(text.count) 个字）"
        case .enter: return "按回车"
        case .delete(let times): return "删除 \(times) 个字"
        case .home: return "回到主屏幕"
        case .appSwitcher: return "打开 App 切换"
        case .back: return "返回上一页"
        case .open(let name): return "打开「\(name)」"
        case .wait(let ms): return "等待 \(String(format: "%.1f", Double(ms) / 1000)) 秒"
        case .point(_, let text): return text.isEmpty ? "请点\(place)" : text
        case .handOver(let text): return text.isEmpty ? "请你在手机上完成这一步" : text
        case .done(let text): return text
        case .fail(let text): return text
        }
    }
}
