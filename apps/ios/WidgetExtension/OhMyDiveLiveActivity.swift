import Foundation
import OhMyDiveCore
import SwiftUI

#if os(iOS)
import ActivityKit
import AppIntents
import WidgetKit

/// 灵动岛与锁屏卡片上的无跳转交互按钮（点击直接通过 App Group + Darwin 通知回传，不打断用户当前前台 App）
public struct DecideApprovalIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "确认或拒绝高危操作"
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "Approval ID")
    public var approvalId: String

    @Parameter(title: "Decision")
    public var decisionRaw: String

    public init() {
        self.approvalId = ""
        self.decisionRaw = ApprovalDecision.denyAndStop.rawValue
    }

    public init(approvalId: String, decision: ApprovalDecision) {
        self.approvalId = approvalId
        self.decisionRaw = decision.rawValue
    }

    public func perform() async throws -> some IntentResult {
        if let uuid = UUID(uuidString: approvalId),
           let decision = ApprovalDecision(rawValue: decisionRaw) {
            let bridge = AppGroupBridge()
            try? bridge.writeApprovalDecision(SharedApprovalAction(approvalId: uuid, decision: decision))
        }
        return .result()
    }
}

public struct StopTaskIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "停止当前任务"
    public static let openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        try? AppGroupBridge().signalStop()
        return .result()
    }
}

@main
struct OhMyDiveWidgetBundle: WidgetBundle {
    var body: some Widget {
        OhMyDiveLiveActivityWidget()
    }
}

struct OhMyDiveLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OhMyDiveActivityAttributes.self) { context in
            // 锁屏实时活动卡片
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: context.state.needsApproval ? "exclamationmark.triangle.fill" : "location.north.fill")
                        .foregroundStyle(context.state.needsApproval ? .orange : .cyan)
                    Text(context.state.needsApproval ? "高危操作 · 等待你确认" : context.attributes.taskTitle)
                        .font(.subheadline.weight(.bold))
                    Spacer()
                    Text("\(context.state.completedSteps)/\(context.state.totalSteps)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if context.state.needsApproval,
                   let app = context.state.approvalAppName,
                   let action = context.state.approvalActionText,
                   let id = context.state.approvalId {
                    Text("\(app) · 即将执行「\(action)」")
                        .font(.caption)
                    HStack(spacing: 8) {
                        Button(intent: DecideApprovalIntent(approvalId: id, decision: .allowOnce)) {
                            Text("允许这一步").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)

                        Button(intent: DecideApprovalIntent(approvalId: id, decision: .userTakeover)) {
                            Text("我来接手").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button(intent: StopTaskIntent()) {
                            Text("停止")
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                    .font(.caption.weight(.bold))
                } else {
                    HStack {
                        Text(context.state.stepSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(intent: StopTaskIntent()) {
                            Label("停止", systemImage: "stop.fill")
                                .font(.caption2.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
            }
            .padding(14)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.needsApproval ? "exclamationmark.shield.fill" : "location.north.fill")
                        .foregroundStyle(context.state.needsApproval ? .orange : .cyan)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.needsApproval ? "等待确认" : context.attributes.taskTitle)
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.completedSteps)/\(context.state.totalSteps)")
                        .font(.caption2.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.needsApproval, let id = context.state.approvalId {
                        HStack(spacing: 8) {
                            Button(intent: DecideApprovalIntent(approvalId: id, decision: .allowOnce)) {
                                Text("允许")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            Button(intent: DecideApprovalIntent(approvalId: id, decision: .userTakeover)) {
                                Text("接手")
                            }
                            .buttonStyle(.bordered)
                            Button(intent: StopTaskIntent()) {
                                Text("停止")
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                        }
                        .font(.caption2.weight(.bold))
                    } else {
                        HStack {
                            Text(context.state.stepSummary)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer()
                            Button(intent: StopTaskIntent()) {
                                Text("停止")
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .font(.caption2.weight(.bold))
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: "location.north.fill")
                    .foregroundStyle(.cyan)
            } compactTrailing: {
                if context.state.needsApproval {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Text("\(context.state.completedSteps)/\(context.state.totalSteps)")
                        .font(.caption2.monospacedDigit())
                }
            } minimal: {
                Image(systemName: context.state.needsApproval ? "exclamationmark.triangle.fill" : "location.north.fill")
                    .foregroundStyle(context.state.needsApproval ? .orange : .cyan)
            }
        }
    }
}
#endif
