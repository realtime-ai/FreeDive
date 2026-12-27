import LiveHarness
import Foundation

/// Inputs evaluated by Plan A (`ScreenshotPolicy`) to decide whether the next planner turn
/// must attach a full screenshot or can safely run text-only to save tokens and TTFA latency.
public struct ScreenshotDecisionInput: Sendable {
    public let stepIndex: Int
    public let goal: String
    public let mode: AgentMode
    public let appName: String
    public let previousAppName: String?
    public let windowTitle: String
    public let previousWindowTitle: String?
    public let screenHash: UInt64
    public let lastSentScreenshotHash: UInt64?
    public let lastAction: AgentAction?
    public let lastShellOutput: String?
    public let lastTypedText: String?
    public let focusedField: String?
    public let hadErrorOrBrake: Bool
    public let modelRequestedScreenshot: Bool
    public let permissionDialogVisible: Bool
    public let hasControlEvidence: Bool

    public init(
        stepIndex: Int,
        goal: String,
        mode: AgentMode,
        appName: String,
        previousAppName: String? = nil,
        windowTitle: String,
        previousWindowTitle: String? = nil,
        screenHash: UInt64,
        lastSentScreenshotHash: UInt64? = nil,
        lastAction: AgentAction? = nil,
        lastShellOutput: String? = nil,
        lastTypedText: String? = nil,
        focusedField: String? = nil,
        hadErrorOrBrake: Bool = false,
        modelRequestedScreenshot: Bool = false,
        permissionDialogVisible: Bool = false,
        hasControlEvidence: Bool = true
    ) {
        self.stepIndex = stepIndex
        self.goal = goal
        self.mode = mode
        self.appName = appName
        self.previousAppName = previousAppName
        self.windowTitle = windowTitle
        self.previousWindowTitle = previousWindowTitle
        self.screenHash = screenHash
        self.lastSentScreenshotHash = lastSentScreenshotHash
        self.lastAction = lastAction
        self.lastShellOutput = lastShellOutput
        self.lastTypedText = lastTypedText
        self.focusedField = focusedField
        self.hadErrorOrBrake = hadErrorOrBrake
        self.modelRequestedScreenshot = modelRequestedScreenshot
        self.permissionDialogVisible = permissionDialogVisible
        self.hasControlEvidence = hasControlEvidence
    }
}

public enum ScreenshotDecision: Equatable, Sendable {
    case attachImage(reason: String)
    case omitImage(notice: String, reason: String)

    public var shouldAttachImage: Bool {
        if case .attachImage = self { return true }
        return false
    }
}

/// Plan A: On-demand screenshot gating + visual frame hash deduplication.
///
/// Red-light rules (NEVER omit screenshot):
/// - Guide mode (needs visual spotlight)
/// - Model explicitly requested a screenshot (`screenshot`)
/// - Previous step had an error, block, or burst brake
/// - System permission dialog / alert is visible
/// - Visual-first tasks on Step 1 (drawing, video frames, layout checks, web/GUI clicking)
/// - Foreground app switched (except verified shell scripts that don't spawn confirmation sheets)
///
/// Green-light rules (SAFE to omit screenshot -> 0 visual tokens):
/// - Step 1 of a pure file/command/scriptable task (batch rename, HTML create, dark mode, Reminders/Pages/Numbers)
/// - Previous `shell` succeeded (`exit=0`) with clear `VERIFY:` or non-empty stdout receipt (no pending sheet)
/// - Previous non-submit `type`/`replace` verified by AX focused field read-back
/// - Screen perceptual hash is identical to the last screenshot already sent to the model
public enum ScreenshotPolicy {

    /// Visual inspection / GUI-heavy keywords where Step 1 MUST include a screenshot.
    private static let visualKeywords: [String] = [
        "画", "白板", "excalidraw", "keynote", "图表", "图例", "颜色", "红色", "绿色", "蓝色",
        "quicktime", "视频", "画面", "帧", "截图", "排版", "好不好看", "外观", "样式", "对齐",
        "2048", "游戏", "点击", "按钮", "滚动", "网页", "浏览器", "搜索", "发帖", "推文",
        "x.com", "twitter", "微信", "企微", "企业微信", "聊天", "发消息", "回复", "看看", "检查界面"
    ]

    /// Pure file / CLI / scriptable macOS task keywords that can safely start text-only on Step 1.
    private static let scriptableGoalKeywords: [String] = [
        "重命名", "改名", "rename", "批量", "文件夹", "目录", "html", "深色模式", "暗黑模式",
        "dark mode", "提醒事项", "reminder", "备忘录", "pages", "写一封信", "写信",
        "创建文件", "新建文件", "写入文件", "脚本", "终端", "shell", "csv", "json"
    ]

    public static func isVisualTask(_ goal: String) -> Bool {
        let lower = goal.lowercased()
        return visualKeywords.contains { lower.contains($0) }
    }

    public static func isScriptableTextFirstGoal(_ goal: String) -> Bool {
        let lower = goal.lowercased()
        guard !isVisualTask(lower) else { return false }
        // PDF extraction or Shortcuts import often depends on currently open Preview window or Add Shortcut sheet.
        if lower.contains("快捷指令") || lower.contains("shortcut") || lower.contains("pdf") {
            return false
        }
        return scriptableGoalKeywords.contains { lower.contains($0) }
    }

    public static func evaluate(_ input: ScreenshotDecisionInput) -> ScreenshotDecision {
        // --- Red-light rules (always attach image) ---
        if input.mode == .guide {
            return .attachImage(reason: "guide_mode")
        }
        if input.modelRequestedScreenshot {
            return .attachImage(reason: "model_requested")
        }
        if input.hadErrorOrBrake {
            return .attachImage(reason: "error_or_brake")
        }
        if input.permissionDialogVisible {
            return .attachImage(reason: "permission_dialog")
        }

        // --- Step 1 rule ---
        if input.stepIndex <= 1 {
            if isScriptableTextFirstGoal(input.goal) {
                return .omitImage(
                    notice: "[首步识别为文件/脚本/可自动化任务，已省去初始整屏截图以提速省 Token；如需查看当前画面请输出 screenshot]",
                    reason: "step1_scriptable"
                )
            }
            return .attachImage(reason: "step1_visual")
        }

        // --- Green-light 1: Verified shell receipt ---
        if case .runShell(let cmd)? = input.lastAction,
           let out = input.lastShellOutput,
           out.hasPrefix("exit=0") {
            let likelyConfirmationSheet = cmd.contains(".shortcut")
                || input.appName.localizedCaseInsensitiveContains("shortcut")
                || input.appName.contains("快捷指令")
            if !likelyConfirmationSheet {
                if let receipt = VerificationReceipt.parse(from: out) {
                    return .omitImage(
                        notice: "[上一步命令执行成功（exit=0）并已返回结构化核验回执（\(receipt.summary)），已省去截图；若已满足目标请直接 done，如需看图请输出 screenshot]",
                        reason: "shell_verify_receipt"
                    )
                }
                let hasSubstantiveStdout = out.contains("stdout=") && !out.hasSuffix("stdout=")
                if hasSubstantiveStdout {
                    return .omitImage(
                        notice: "[上一步命令执行成功（exit=0）且已有明确输出回执，已省去截图以提速省 Token；如需查看画面请输出 screenshot]",
                        reason: "shell_stdout_receipt"
                    )
                }
            }
        }

        // --- Red-light: rightClick / hover reveals floating menus or tooltips not present in static AX ---
        if let lastAction = input.lastAction {
            switch lastAction {
            case .rightClick, .hover:
                return .attachImage(reason: "context_menu_or_hover")
            default:
                break
            }
        }

        // --- Red-light: Foreground app switched (needs fresh visual context) ---
        if let prevApp = input.previousAppName,
           !prevApp.isEmpty,
           !input.appName.isEmpty,
           prevApp != input.appName {
            return .attachImage(reason: "app_switched")
        }

        // A matching perceptual hash alone cannot verify a small change on a visual-only surface.
        if !input.hasControlEvidence {
            return .attachImage(reason: "visual_only")
        }

        // --- Green-light 2: AX read-back verified non-submit typing ---
        if let action = input.lastAction,
           let typed = input.lastTypedText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !typed.isEmpty,
           let focused = input.focusedField,
           focused.contains(typed) {
            switch action {
            case .type(_, _, _, _, let submit) where !submit,
                 .replace(_, _, _, _, let submit) where !submit:
                return .omitImage(
                    notice: "[辅助功能已读回当前输入框内容与刚输入的文本一致，已省去整屏截图；请继续下一步，如需看图请输出 screenshot]",
                    reason: "ax_type_verified"
                )
            default:
                break
            }
        }

        // --- Green-light 3: Screen perceptual hash deduplication ---
        if let prevHash = input.lastSentScreenshotHash,
           prevHash != 0,
           input.screenHash == prevHash,
           input.windowTitle == (input.previousWindowTitle ?? input.windowTitle) {
            return .omitImage(
                notice: "[画面指纹与上一张已发截图完全一致（屏幕像素未发生显著变化），已跳过重复上传相同大图；请结合最新控件列表与上一步结果判断换策略或收尾，如需强制重拍请输出 screenshot]",
                reason: "frame_hash_dedup"
            )
        }

        // Default: attach image whenever screen visually changed or no hard receipt applies.
        return .attachImage(reason: "screen_changed")
    }
}
