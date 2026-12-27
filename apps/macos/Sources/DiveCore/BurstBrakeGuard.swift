import LiveHarness
import Foundation

/// Plan C: Four hard emergency brakes for streamed multi-action bursts.
///
/// Even when the planner emits 2..5 actions in one streamed burst, every chained action
/// (position >= 2) must pass all 4 brakes before firing:
/// 1. Brake 1 (Focus / Prior-failure): previous action failed OR focused control is not editable before blind typing.
/// 2. Brake 2 (Unexpected Popup / Permission Dialog): a macOS TCC permission prompt or unexpected modal sheet/alert appeared mid-burst.
/// 3. Brake 3 (Foreground Window Steal): another app unexpectedly stole foreground focus mid-burst.
/// 4. Brake 4 (Sensitive Action Isolation): send / post / delete / pay / submit-order / quit / chat-submit is NEVER chained behind earlier actions; it must stop the burst and run in its own isolated turn with a fresh screenshot.
public enum BurstBrakeKind: String, Equatable, Sendable {
    case focusOrPriorFailure = "brake1_focus_or_failure"
    case unexpectedPopup = "brake2_unexpected_popup"
    case windowStolen = "brake3_window_stolen"
    case sensitiveActionIsolated = "brake4_sensitive_isolated"
}

public enum BurstBrakeVerdict: Equatable, Sendable {
    case proceed
    case brake(kind: BurstBrakeKind, userNotice: String, plannerHint: String)
}

public struct BurstStepCheckInput: Sendable {
    public let action: AgentAction
    /// Zero-based index inside the current streamed burst (0 = first action, >= 1 = chained follow-up).
    public let burstIndex: Int
    public let previousAction: AgentAction?
    public let resolvedElementTitle: String?
    public let expectedAppPID: Int32
    public let selfPID: Int32
    public let frontmostPID: Int32
    public let frontmostBundleID: String?
    public let frontmostAppName: String?
    public let expectedAppName: String
    public let windowTitle: String
    /// Whether live AX focus currently sits on an editable input/document area (nil = unknown/unavailable).
    public let liveFocusIsEditable: Bool?
    /// Whether a new modal sheet / dialog / alert appeared since the burst started.
    public let newModalPopupAppeared: Bool

    public init(
        action: AgentAction,
        burstIndex: Int,
        previousAction: AgentAction? = nil,
        resolvedElementTitle: String? = nil,
        expectedAppPID: Int32,
        selfPID: Int32,
        frontmostPID: Int32,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        expectedAppName: String,
        windowTitle: String,
        liveFocusIsEditable: Bool? = nil,
        newModalPopupAppeared: Bool = false
    ) {
        self.action = action
        self.burstIndex = burstIndex
        self.previousAction = previousAction
        self.resolvedElementTitle = resolvedElementTitle
        self.expectedAppPID = expectedAppPID
        self.selfPID = selfPID
        self.frontmostPID = frontmostPID
        self.frontmostBundleID = frontmostBundleID
        self.frontmostAppName = frontmostAppName
        self.expectedAppName = expectedAppName
        self.windowTitle = windowTitle
        self.liveFocusIsEditable = liveFocusIsEditable
        self.newModalPopupAppeared = newModalPopupAppeared
    }
}

public enum BurstBrakeGuard {

    private static let sensitiveButtonKeywords: [String] = [
        "发送", "发布", "发帖", "群发", "删除", "彻底删除", "移到废纸篓", "清空", "销毁",
        "支付", "付款", "立即购买", "确认支付", "提交订单", "转账", "确认转账",
        "退出登录", "注销", "卸载", "格式化", "抹掉",
        "send", "post", "publish", "tweet", "delete", "remove", "erase", "empty trash",
        "pay", "purchase", "checkout", "buy now", "submit order", "transfer", "sign out", "log out"
    ]

    private static let messagingOrSocialApps: [String] = [
        "wechat", "微信", "wecom", "企业微信", "messages", "信息", "mail", "邮件",
        "slack", "discord", "telegram", "feishu", "飞书", "lark", "dingtalk", "钉钉", "raft"
    ]

    private static let messagingOrSocialTitles: [String] = [
        "x.com", "twitter", "gmail", "outlook", "发帖", "新邮件", "compose"
    ]

    public static func isMessagingOrSocialContext(appName: String, windowTitle: String) -> Bool {
        let lowerApp = appName.lowercased()
        if messagingOrSocialApps.contains(where: { lowerApp.contains($0) }) {
            return true
        }
        let lowerTitle = windowTitle.lowercased()
        return messagingOrSocialTitles.contains(where: { lowerTitle.contains($0) })
    }

    /// Returns `true` when `action` is externally visible, destructive, or irreversible
    /// and therefore must NEVER piggyback as step >= 2 of a multi-action burst.
    public static func isSensitiveAction(
        _ action: AgentAction,
        resolvedElementTitle: String?,
        appName: String,
        windowTitle: String
    ) -> Bool {
        switch action {
        case .click(_, _, _, let label),
             .doubleClick(_, _, _, let label),
             .tripleClick(_, _, _, let label),
             .rightClick(_, _, _, let label),
             .middleClick(_, _, _, let label),
             .modifierClick(_, _, _, _, let label):
            let combined = [label, resolvedElementTitle ?? ""]
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !combined.isEmpty else { return false }
            return sensitiveButtonKeywords.contains { combined.contains($0) }

        case .type(_, _, _, _, let submit), .replace(_, _, _, _, let submit):
            if submit && isMessagingOrSocialContext(appName: appName, windowTitle: windowTitle) {
                return true
            }
            return false

        case .hotkey(let key, let mods):
            let k = key.lowercased()
            let modSet = Set(mods.map { $0.lowercased() })
            // Cmd+Q (quit app) or Cmd+Backspace (delete) must never ride inside a burst.
            if modSet.contains("cmd") && (k == "q" || k == "backspace" || k == "delete") {
                return true
            }
            // Submitting via Return / Cmd+Return inside a chat/mail/social window must be isolated
            // so the model sees the composed message on screen before sending.
            if (k == "return" || k == "enter") && isMessagingOrSocialContext(appName: appName, windowTitle: windowTitle) {
                // Allow pressing Return in a search box (non-sensitive), block in chat/compose if not clearly searching.
                let lowerTitle = windowTitle.lowercased()
                if !lowerTitle.contains("search") && !windowTitle.contains("搜索") {
                    return true
                }
            }
            return false

        default:
            return false
        }
    }

    /// Evaluates all four emergency brakes for an action inside a streamed burst.
    public static func evaluate(_ input: BurstStepCheckInput) -> BurstBrakeVerdict {
        // Line 1 is not a chained follow-up; normal single-step safety/focus checks apply.
        guard input.burstIndex >= 1 else { return .proceed }

        // --- Brake 2: Unexpected permission dialog or modal popup ---
        let allowsAppSwitch: Bool = {
            switch input.previousAction {
            case .openApp, .openURL, .switchDisplay: return true
            case .hotkey(let key, let mods) where key == "tab" && mods.contains("cmd"): return true
            default: return false
            }
        }()

        let focusSteal = FocusStealGuard.evaluate(
            expectedPID: input.expectedAppPID,
            selfPID: input.selfPID,
            frontmostPID: input.frontmostPID,
            frontmostBundleID: input.frontmostBundleID,
            frontmostAppName: input.frontmostAppName,
            isChainedStep: true,
            allowsAppSwitch: allowsAppSwitch
        )

        switch focusSteal {
        case .permissionDialog(let bundleID):
            return .brake(
                kind: .unexpectedPopup,
                userNotice: "检测到系统权限弹窗，已急刹车取消后续连发",
                plannerHint: "🛑 连发急刹车②：执行中途弹出系统权限框（\(bundleID)），已立即取消后续连发动作并重拍截图，请先处理该弹窗。"
            )
        case .focusStolen(let actualApp):
            return .brake(
                kind: .windowStolen,
                userNotice: "前台窗口突变为「\(actualApp)」，已急刹车取消后续连发",
                plannerHint: "🛑 连发急刹车③：前台窗口意外被「\(actualApp)」抢走（原目标为「\(input.expectedAppName)」），已立即取消后续连发动作防止误输入，请看最新截图重新定位。"
            )
        case .ok:
            break
        }

        if input.newModalPopupAppeared {
            return .brake(
                kind: .unexpectedPopup,
                userNotice: "检测到新弹出的提示窗口，已急刹车取消后续连发",
                plannerHint: "🛑 连发急刹车②：执行上一步后出现了新的弹窗/对话框，已立即取消后续连发动作并重拍截图，请先看清弹窗内容再处理。"
            )
        }

        // --- Brake 4: Sensitive action burst-isolation iron rule ---
        if isSensitiveAction(
            input.action,
            resolvedElementTitle: input.resolvedElementTitle,
            appName: input.expectedAppName,
            windowTitle: input.windowTitle
        ) {
            return .brake(
                kind: .sensitiveActionIsolated,
                userNotice: "拦截敏感连发动作「\(input.action.shortDescription)」，将单独看图确认",
                plannerHint: "🛑 连发急刹车④：动作「\(input.action.shortDescription)」属于对外发送/删除/敏感操作，禁止搭连发便车！前面安全步骤已执行完成，请先核对最新截图中的内容无误，再在独立一轮里执行该操作。"
            )
        }

        // --- Brake 1: Missed click / lost focus before blind typing ---
        switch input.action {
        case .type(_, let elementId, let x, let y, _),
             .replace(_, let elementId, let x, let y, _):
            if elementId == nil && x == nil && y == nil,
               input.liveFocusIsEditable != true {
                return .brake(
                    kind: .focusOrPriorFailure,
                    userNotice: "点击未落入输入框，已急刹车取消后续输入",
                    plannerHint: "🛑 连发急刹车①：上一步点击后当前焦点未落在可编辑输入框中，已立即取消后续盲打输入并重拍截图，请核对截图重新聚焦目标输入框。"
                )
            }
        default:
            break
        }

        return .proceed
    }
}
