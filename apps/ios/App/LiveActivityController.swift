import Foundation
import OhMyDiveCore

#if os(iOS)
import ActivityKit

/// 系统级灵动岛 & 锁屏实时活动（ActivityKit）生命周期控制器：
/// 将 DiveSessionStore 的实时计划与高危审批状态推送至系统 Dynamic Island 与锁屏卡片。
/// 仅在主线程保存 Activity ID，通过局部查找调用 ActivityKit 异步接口，满足 Swift 6 严格并发隔离。
@MainActor
final class LiveActivityController {
    private var currentActivityID: String?
    private var currentTaskTitle: String?

    init() {
        if let first = Activity<OhMyDiveActivityAttributes>.activities.first {
            currentActivityID = first.id
            currentTaskTitle = first.attributes.taskTitle
        }
    }

    func sync(snapshot: SharedLiveActivitySnapshot) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = OhMyDiveActivityAttributes.ContentState(
            stepSummary: snapshot.stepSummary,
            completedSteps: snapshot.completedSteps,
            totalSteps: snapshot.totalSteps,
            needsApproval: snapshot.pendingApproval != nil,
            approvalId: snapshot.pendingApproval?.id.uuidString,
            approvalAppName: snapshot.pendingApproval?.appName,
            approvalActionText: snapshot.pendingApproval?.actionSummary
        )
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(300))

        if snapshot.isRunning || snapshot.pendingApproval != nil {
            if let existingID = currentActivityID, currentTaskTitle == snapshot.taskTitle {
                Task {
                    await Self.updateActivity(id: existingID, content: content)
                }
            } else {
                let staleID = currentActivityID
                let title = snapshot.taskTitle
                currentTaskTitle = title
                Task {
                    if let staleID {
                        await Self.endActivity(id: staleID, content: nil, dismissalPolicy: .immediate)
                    }
                    let newID = Self.requestActivity(taskTitle: title, content: content)
                    await MainActor.run {
                        self.currentActivityID = newID
                    }
                }
            }
        } else if let existingID = currentActivityID {
            currentActivityID = nil
            currentTaskTitle = nil
            Task {
                await Self.endActivity(
                    id: existingID,
                    content: content,
                    dismissalPolicy: .after(Date().addingTimeInterval(8))
                )
            }
        }
    }

    func endAllImmediately() {
        currentActivityID = nil
        currentTaskTitle = nil
        Task {
            await Self.endAllActivitiesImmediately()
        }
    }

    private nonisolated static func requestActivity(
        taskTitle: String,
        content: ActivityContent<OhMyDiveActivityAttributes.ContentState>
    ) -> String? {
        let attributes = OhMyDiveActivityAttributes(taskTitle: taskTitle)
        return try? Activity<OhMyDiveActivityAttributes>.request(
            attributes: attributes,
            content: content,
            pushType: nil
        ).id
    }

    private nonisolated static func updateActivity(
        id: String,
        content: ActivityContent<OhMyDiveActivityAttributes.ContentState>
    ) async {
        guard let activity = Activity<OhMyDiveActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.update(content)
    }

    private nonisolated static func endActivity(
        id: String,
        content: ActivityContent<OhMyDiveActivityAttributes.ContentState>?,
        dismissalPolicy: ActivityUIDismissalPolicy
    ) async {
        guard let activity = Activity<OhMyDiveActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.end(content, dismissalPolicy: dismissalPolicy)
    }

    private nonisolated static func endAllActivitiesImmediately() async {
        let ids = Activity<OhMyDiveActivityAttributes>.activities.map(\.id)
        for id in ids {
            await endActivity(id: id, content: nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
