import Foundation

/// What must not happen on the phone without the person. The words follow `SafetyGuard` of the iOS app.
public enum PhoneRisk: Equatable, Sendable {
    /// Money.
    case payment(String)
    case deletion(String)
    /// Something that others get to see.
    case send(String)
    /// Password, code or face: the person does it, the agent never.
    case credential(String)

    private static let payment = [
        "支付", "付款", "转账", "免密", "立即购买", "提交订单", "确认订单", "去结算", "结算", "提现", "充值", "发红包", "塞钱",
        "订阅", "pay", "checkout", "purchase", "buy", "place order", "transfer", "subscribe",
    ]
    private static let deletion = [
        "删除", "清空", "注销", "移除", "卸载", "抹掉", "还原", "恢复出厂", "格式化", "退出群聊", "解除好友",
        "delete", "remove", "erase", "uninstall", "wipe", "reset", "clear",
    ]
    private static let send = [
        "发送", "群发", "发布", "发表", "提交", "拨打", "呼叫", "send", "publish", "post", "submit", "call", "tweet",
    ]
    private static let credential = [
        "密码", "验证码", "校验码", "动态码", "面容", "触控 id", "cvv", "安全码",
        "password", "passcode", "verification code", "security code", "face id", "touch id", "otp",
    ]
    /// Buttons that only repeat what the page above them says.
    private static let agreeing = [
        "确定", "确认", "完成", "继续", "同意", "好", "是", "允许", "下一步", "ok", "yes", "confirm", "continue", "done", "agree",
    ]
    private static let searching = ["搜索", "搜一搜", "search", "网址", "前往", "safari"]

    public static func of(_ action: PhoneAction, on screen: PhoneScreenText) -> PhoneRisk? {
        switch action {
        case .tap, .doubleTap, .longPress: return ofTap(action, on: screen)
        case .type: return asksForSecret(screen).map { .credential($0) }
        case .enter:
            if let secret = asksForSecret(screen) { return .credential(secret) }
            // In a chat it sends. Whether this is one cannot be seen, so only a search goes without a question.
            return first(of: searching, in: screen.joined) == nil ? .send("回车") : nil
        default: return nil
        }
    }

    private static func ofTap(_ action: PhoneAction, on screen: PhoneScreenText) -> PhoneRisk? {
        let label = action.label(on: screen)
        guard !label.isEmpty else {
            // A button without words on a page about money, such as a picture of a fingerprint.
            return first(of: ["确认付款", "确认支付", "支付密码", "confirm payment", "double click to pay"], in: screen.joined)
                .map { .payment($0) }
        }
        // A long line is something to read or to open, not a button.
        if label.count <= 20 {
            if first(of: payment, in: label) != nil { return .payment(label) }
            if first(of: deletion, in: label) != nil { return .deletion(label) }
            if first(of: send, in: label) != nil { return .send(label) }
        }
        guard agreeing.contains(PhoneTextLine.plain(label)) else { return nil }
        if let word = first(of: payment, in: screen.joined) { return .payment("\(label)（\(word)）") }
        if let word = first(of: deletion, in: screen.joined) { return .deletion("\(label)（\(word)）") }
        return nil
    }

    /// Only short lines: an article about passwords is no place to enter one.
    private static func asksForSecret(_ screen: PhoneScreenText) -> String? {
        screen.lines.map(\.text).first { $0.count <= 24 && first(of: credential, in: $0) != nil }
    }

    /// Chinese words anywhere, English ones only as whole words: "post" is not in "Postcode".
    private static func first(of words: [String], in text: String) -> String? {
        let text = text.lowercased()
        return words.first { word in
            guard let start = word.unicodeScalars.first, start.isASCII else { return text.contains(word) }
            var from = text.startIndex
            while let range = text.range(of: word, range: from..<text.endIndex) {
                let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
                let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
                if !isLatinLetter(before), !isLatinLetter(after) { return true }
                from = range.upperBound
            }
            return false
        }
    }

    private static func isLatinLetter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isASCII && character.isLetter
    }

    public var isForPerson: Bool {
        if case .credential = self { return true }
        return false
    }

    public var question: String {
        switch self {
        case .payment(let label): return "这一步可能会付款或产生费用：「\(label)」。要继续吗？"
        case .deletion(let label): return "这一步可能会删除内容，且无法恢复：「\(label)」。要继续吗？"
        case .send(let label): return "这一步可能会把内容发给别人：「\(label)」。要继续吗？"
        case .credential: return "这里需要密码、验证码或身份验证。请你在手机上亲自完成，然后点「已完成，下一步」。"
        }
    }
}
