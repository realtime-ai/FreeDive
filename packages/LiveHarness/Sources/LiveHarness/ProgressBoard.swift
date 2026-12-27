import Foundation

/// Immutable UI/telemetry snapshot of the pinned long-task progress board.
public struct ProgressBoardSnapshot: Equatable, Sendable {
    public let goal: String
    public let currentPhase: String
    public let completedCount: Int
    public let recentMilestones: [String]
    public let openIssues: [String]
    public let version: Int

    public init(
        goal: String,
        currentPhase: String,
        completedCount: Int,
        recentMilestones: [String],
        openIssues: [String],
        version: Int
    ) {
        self.goal = goal
        self.currentPhase = currentPhase
        self.completedCount = completedCount
        self.recentMilestones = recentMilestones
        self.openIssues = openIssues
        self.version = version
    }

    public var compactBanner: String {
        var parts: [String] = []
        if !currentPhase.isEmpty {
            parts.append("当前：\(currentPhase)")
        }
        if completedCount > 0 {
            parts.append("已完成 \(completedCount) 项阶段进展")
        }
        if let issue = openIssues.last, !issue.isEmpty {
            parts.append("待处理：\(issue)")
        }
        return parts.joined(separator: " · ")
    }
}

/// Pinned, never-pruned progress board for long-running continuous tasks:
/// retains the overall goal, completed milestones, active phase, and unresolved blockers
/// across hours of execution even after `ContextThread` batch-prunes old screenshots and AX states.
///
/// Designed to be KV-cache friendly: tracks a `dirty` flag and only recommends flushing into
/// `ContextThread.pinnedProgressBoard` on meaningful phase/milestone changes, context prune boundaries,
/// or periodic consolidation intervals rather than invalidating the prompt prefix on every single micro-step.
public struct ProgressBoard: Equatable, Sendable {
    public static let maxVisibleMilestones = 10
    public static let maxOpenIssues = 4
    public static let maxRenderedChars = 900

    public private(set) var goal: String
    public private(set) var currentPhase: String
    public private(set) var completedMilestones: [String] = []
    public private(set) var archivedMilestoneCount: Int = 0
    public private(set) var openIssues: [String] = []
    public private(set) var visitedApps: [String] = []
    public private(set) var version: Int = 0
    public private(set) var stepsSinceLastFlush: Int = 0
    public private(set) var hasUnflushedImportantChange: Bool = false

    private var lastAppName: String = ""
    private var lastWindowTitle: String = ""

    public init(goal: String, initialPhase: String = "开始观察当前屏幕并推进目标") {
        self.goal = Self.clip(goal, limit: 220)
        self.currentPhase = Self.clip(initialPhase, limit: 140)
        self.version = 1
        self.hasUnflushedImportantChange = true
    }

    public var totalCompletedMilestones: Int {
        archivedMilestoneCount + completedMilestones.count
    }

    public var snapshot: ProgressBoardSnapshot {
        ProgressBoardSnapshot(
            goal: goal,
            currentPhase: currentPhase,
            completedCount: totalCompletedMilestones,
            recentMilestones: completedMilestones,
            openIssues: openIssues,
            version: version
        )
    }

    /// Updates the high-level goal when the user steers or continues in the same conversation.
    public mutating func updateGoal(_ newGoal: String, note: String? = nil) {
        let trimmed = Self.clip(newGoal, limit: 220)
        guard !trimmed.isEmpty else { return }
        if trimmed != goal {
            if let note, !note.isEmpty {
                recordMilestone(note)
            }
            goal = trimmed
            openIssues.removeAll(keepingCapacity: true)
            version += 1
            hasUnflushedImportantChange = true
        }
    }

    /// Updates the active stage summary (e.g., from background slow planner or phase transition).
    public mutating func setCurrentPhase(_ phase: String, important: Bool = true) {
        let cleaned = Self.clip(phase, limit: 140)
        guard !cleaned.isEmpty, cleaned != currentPhase else { return }
        currentPhase = cleaned
        version += 1
        if important {
            hasUnflushedImportantChange = true
        }
    }

    /// Appends a deduplicated milestone to the pinned completed list.
    /// Older milestones beyond `maxVisibleMilestones` roll into `archivedMilestoneCount`.
    @discardableResult
    public mutating func recordMilestone(_ text: String) -> Bool {
        let cleaned = Self.clip(text, limit: 90)
        guard !cleaned.isEmpty else { return false }
        if completedMilestones.last == cleaned {
            return false
        }
        completedMilestones.append(cleaned)
        if completedMilestones.count > Self.maxVisibleMilestones {
            let overflow = completedMilestones.count - Self.maxVisibleMilestones
            completedMilestones.removeFirst(overflow)
            archivedMilestoneCount += overflow
        }
        version += 1
        hasUnflushedImportantChange = true
        return true
    }

    /// Records an active blocker / failed strategy so the model remembers not to repeat it
    /// even after old history messages are pruned.
    public mutating func recordOpenIssue(_ issue: String) {
        let cleaned = Self.clip(issue, limit: 110)
        guard !cleaned.isEmpty else { return }
        if let existingIdx = openIssues.firstIndex(of: cleaned) {
            openIssues.remove(at: existingIdx)
        }
        openIssues.append(cleaned)
        if openIssues.count > Self.maxOpenIssues {
            openIssues.removeFirst(openIssues.count - Self.maxOpenIssues)
        }
        version += 1
        hasUnflushedImportantChange = true
    }

    /// Clears resolved blockers once real progress resumes.
    public mutating func clearOpenIssues() {
        guard !openIssues.isEmpty else { return }
        openIssues.removeAll(keepingCapacity: true)
        version += 1
        hasUnflushedImportantChange = true
    }

    /// Automatically extracts semantic milestones and phase updates from an executed step without extra LLM calls.
    /// Returns `true` if a meaningful milestone was recorded on this step.
    @discardableResult
    public mutating func recordStepOutcome(
        actions: [AgentAction],
        summary: String,
        appName: String,
        windowTitle: String,
        shellOutput: String? = nil
    ) -> Bool {
        stepsSinceLastFlush += 1
        var milestoneAdded = false

        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanApp.isEmpty && !visitedApps.contains(cleanApp) {
            visitedApps.append(cleanApp)
            if visitedApps.count > 6 {
                visitedApps.removeFirst(visitedApps.count - 6)
            }
        }

        if !cleanApp.isEmpty && (cleanApp != lastAppName || (!cleanTitle.isEmpty && cleanTitle != lastWindowTitle && lastAppName == cleanApp && lastWindowTitle != "")) {
            let phaseText = cleanTitle.isEmpty ? "在 \(cleanApp) 中操作" : "在 \(cleanApp)（\(Self.clip(cleanTitle, limit: 36))）中操作"
            setCurrentPhase(phaseText, important: cleanApp != lastAppName)
            if !lastAppName.isEmpty && cleanApp != lastAppName {
                milestoneAdded = recordMilestone("已切换至 \(cleanApp)") || milestoneAdded
            }
        }
        lastAppName = cleanApp
        lastWindowTitle = cleanTitle

        for action in actions {
            switch action {
            case .openApp(let name):
                milestoneAdded = recordMilestone("已打开应用：\(name)") || milestoneAdded
                setCurrentPhase("操作 \(name)", important: true)
            case .openURL(let url):
                let host = url.host ?? url.absoluteString
                milestoneAdded = recordMilestone("已访问：\(host)") || milestoneAdded
                setCurrentPhase("在 \(host) 中推进目标", important: true)
            case .runShell:
                if let out = shellOutput {
                    if let receipt = VerificationReceipt.parse(from: out) {
                        milestoneAdded = recordMilestone("已核验完成：\(Self.clip(receipt.summary, limit: 70))") || milestoneAdded
                        clearOpenIssues()
                    } else if out.hasPrefix("exit=0") {
                        milestoneAdded = recordMilestone("脚本执行成功：\(Self.clip(summary, limit: 60))") || milestoneAdded
                        clearOpenIssues()
                    } else if !out.hasPrefix("exit=blocked_by_permission_dialog") {
                        recordOpenIssue("命令失败：\(Self.clip(out, limit: 80))")
                    }
                }
            case .type(let text, _, _, _, let submit), .replace(let text, _, _, _, let submit):
                if submit {
                    let target = cleanApp.isEmpty ? "当前窗口" : cleanApp
                    milestoneAdded = recordMilestone("已在 \(target) 提交输入「\(Self.clip(text, limit: 24))」") || milestoneAdded
                }
            case .done(let doneSummary):
                if !doneSummary.isEmpty {
                    milestoneAdded = recordMilestone("完成：\(doneSummary)") || milestoneAdded
                }
            default:
                break
            }
        }

        return milestoneAdded
    }

    /// Returns whether the pinned board should be flushed into `ContextThread.pinnedProgressBoard` now.
    /// Flushes immediately on important milestone/issue changes, when a prune just rewrote the prefix,
    /// or every `periodicInterval` steps so KV-cache prefix hits remain high between checkpoints.
    public func shouldFlushToContext(justPruned: Bool = false, periodicInterval: Int = 8) -> Bool {
        if justPruned { return true }
        if hasUnflushedImportantChange { return true }
        return stepsSinceLastFlush >= max(1, periodicInterval)
    }

    /// Renders a compact, bounded pinned progress board block for injection into `ContextThread`
    /// and marks the board as flushed.
    public mutating func flushForContext() -> String {
        stepsSinceLastFlush = 0
        hasUnflushedImportantChange = false
        return renderForPrompt()
    }

    /// Deterministic compact rendering kept strictly under `maxRenderedChars`.
    public func renderForPrompt() -> String {
        var lines: [String] = []
        lines.append("总目标：\(goal)")
        if !currentPhase.isEmpty {
            lines.append("当前阶段：\(currentPhase)")
        }
        if totalCompletedMilestones > 0 {
            lines.append("已完成进度（共 \(totalCompletedMilestones) 项）：")
            if archivedMilestoneCount > 0 {
                lines.append("- （前期已完成 \(archivedMilestoneCount) 项阶段操作）")
            }
            for item in completedMilestones {
                lines.append("- \(item)")
            }
        } else {
            lines.append("已完成进度：尚在进行首阶段操作")
        }
        if !openIssues.isEmpty {
            lines.append("遗留/待避坑问题：")
            for issue in openIssues {
                lines.append("- \(issue)")
            }
        }
        let joined = lines.joined(separator: "\n")
        if joined.count <= Self.maxRenderedChars {
            return joined
        }
        return String(joined.prefix(Self.maxRenderedChars - 1)) + "…"
    }

    private static func clip(_ text: String, limit: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(max(1, limit - 1))) + "…"
    }
}
