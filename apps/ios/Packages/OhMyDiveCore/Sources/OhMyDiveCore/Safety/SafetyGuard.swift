import Foundation

public enum RiskCategory: String, Codable, Equatable, Sendable {
    case payment
    case deletion
    case credential
    case externalSend
    case manualConfirm

    public var title: String {
        switch self {
        case .payment: return "支付与财务操作"
        case .deletion: return "删除或不可逆操作"
        case .credential: return "密码与验证信息"
        case .externalSend: return "对外发送消息或发布"
        case .manualConfirm: return "每步人工确认"
        }
    }
}

public enum ApprovalDecision: String, Codable, Equatable, Sendable {
    case allowOnce
    case userTakeover
    case denyAndStop
}

public struct ApprovalRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let category: RiskCategory
    public let appName: String
    public let actionSummary: String
    public let reason: String
    public let action: HardwareAction
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        category: RiskCategory,
        appName: String,
        actionSummary: String,
        reason: String,
        action: HardwareAction,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.category = category
        self.appName = appName
        self.actionSummary = actionSummary
        self.reason = reason
        self.action = action
        self.createdAt = createdAt
    }
}

/// 高危操作安全护栏：
/// 在动作发给 ESP32 之前进行强拦截，确保支付、删除、密码/验证码、对外群发必须由用户显式确认。
public struct SafetyGuard: Sendable {
    private static let paymentKeywords = [
        "支付", "付款", "转账", "确认订单", "免密", "立即购买", "结算", "提现", "红包",
        "pay", "checkout", "purchase", "apple pay", "wallet", "transfer", "¥", "$"
    ]
    private static let deletionKeywords = [
        "删除", "清空", "注销", "移除", "卸载", "恢复出厂", "格式化",
        "delete", "remove", "erase", "uninstall", "wipe"
    ]
    private static let credentialKeywords = [
        "密码", "验证码", "面容", "指纹", "锁屏", "授权登录", "银行卡", "cvv",
        "password", "passcode", "otp", "verification code", "face id", "touch id", "pin"
    ]
    private static let sendKeywords = [
        "发送", "群发", "发布", "发表", "提交申请", "send", "publish", "post"
    ]

    public let level: SafetyLevel

    public init(level: SafetyLevel = .highRiskOnly) {
        self.level = level
    }

    public func evaluate(
        action: HardwareAction,
        targetLabel: String?,
        screenContext: String,
        appName: String
    ) -> ApprovalRequest? {
        if case .emergencyStop = action { return nil }

        // 仅检查面向用户的目标控件文案与动作摘要，避免把内部描述词（如“发送快捷键”）误判为对外发消息
        let targetText = [targetLabel ?? "", action.summary]
            .joined(separator: " ")
            .lowercased()
        let fullText = [targetText, screenContext.lowercased()].joined(separator: " ")

        if let hit = Self.firstMatch(in: fullText, keywords: Self.credentialKeywords) {
            return ApprovalRequest(
                category: .credential,
                appName: appName,
                actionSummary: targetLabel ?? action.summary,
                reason: "检测到密码或身份验证场景（命中「\(hit)」），建议你亲自接手输入。",
                action: action
            )
        }
        if let hit = Self.firstMatch(in: fullText, keywords: Self.paymentKeywords) {
            return ApprovalRequest(
                category: .payment,
                appName: appName,
                actionSummary: targetLabel ?? action.summary,
                reason: "检测到支付/金额相关动作（命中「\(hit)」），已暂停硬件指令，等待你亲自确认。",
                action: action
            )
        }
        if let hit = Self.firstMatch(in: targetText, keywords: Self.deletionKeywords) {
            return ApprovalRequest(
                category: .deletion,
                appName: appName,
                actionSummary: targetLabel ?? action.summary,
                reason: "检测到不可逆删除风险（命中「\(hit)」），需你确认后才继续。",
                action: action
            )
        }
        if case .tap = action, let hit = Self.firstMatch(in: targetText, keywords: Self.sendKeywords) {
            return ApprovalRequest(
                category: .externalSend,
                appName: appName,
                actionSummary: targetLabel ?? action.summary,
                reason: "检测到对外发送/发布动作（命中「\(hit)」），避免误发，请确认。",
                action: action
            )
        }

        if level == .everyAction {
            return ApprovalRequest(
                category: .manualConfirm,
                appName: appName,
                actionSummary: targetLabel ?? action.summary,
                reason: "你开启了「每步确认」模式，确认后才下发该动作。",
                action: action
            )
        }

        return nil
    }

    private static func firstMatch(in text: String, keywords: [String]) -> String? {
        for kw in keywords {
            if matchesKeyword(kw, in: text) { return kw }
        }
        return nil
    }

    /// 英文短词（如 "pin" / "pay" / "post" / "send"）按 ASCII 词边界匹配，避免把 "dianping" / "shopping" / "poster" 误判为高危词；
    /// 中文关键词与货币符号（¥/$）继续保持全串子串匹配。
    private static func matchesKeyword(_ keyword: String, in text: String) -> Bool {
        let isASCIIWord = keyword.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == " ")
        }
        guard isASCIIWord else {
            return text.contains(keyword)
        }
        let escaped = NSRegularExpression.escapedPattern(for: keyword)
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}
