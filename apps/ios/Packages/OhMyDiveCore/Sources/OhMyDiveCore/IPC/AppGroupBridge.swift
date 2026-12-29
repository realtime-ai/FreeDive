import Foundation
#if os(iOS) && canImport(ActivityKit)
import ActivityKit

/// 主 App 与 WidgetExtension 共享的灵动岛 / 锁屏实时活动数据结构。
public struct OhMyDiveActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var stepSummary: String
        public var completedSteps: Int
        public var totalSteps: Int
        public var needsApproval: Bool
        public var approvalId: String?
        public var approvalAppName: String?
        public var approvalActionText: String?

        public init(
            stepSummary: String,
            completedSteps: Int,
            totalSteps: Int,
            needsApproval: Bool = false,
            approvalId: String? = nil,
            approvalAppName: String? = nil,
            approvalActionText: String? = nil
        ) {
            self.stepSummary = stepSummary
            self.completedSteps = completedSteps
            self.totalSteps = totalSteps
            self.needsApproval = needsApproval
            self.approvalId = approvalId
            self.approvalAppName = approvalAppName
            self.approvalActionText = approvalActionText
        }
    }

    public var taskTitle: String

    public init(taskTitle: String) {
        self.taskTitle = taskTitle
    }
}
#endif

/// App 与 WidgetExtension（灵动岛）之间的共享容器通信桥。
/// 遵循无文件锁原子写入（atomic write），避免扩展被挂起时触发 iOS 0xdead10cc 崩溃。
public struct SharedLiveActivitySnapshot: Codable, Equatable, Sendable {
    public var taskTitle: String
    public var stepSummary: String
    public var completedSteps: Int
    public var totalSteps: Int
    public var isRunning: Bool
    public var pendingApproval: ApprovalRequest?
    public var updatedAt: Date

    public init(
        taskTitle: String,
        stepSummary: String,
        completedSteps: Int,
        totalSteps: Int,
        isRunning: Bool,
        pendingApproval: ApprovalRequest? = nil,
        updatedAt: Date = Date()
    ) {
        self.taskTitle = taskTitle
        self.stepSummary = stepSummary
        self.completedSteps = completedSteps
        self.totalSteps = totalSteps
        self.isRunning = isRunning
        self.pendingApproval = pendingApproval
        self.updatedAt = updatedAt
    }
}

public struct SharedApprovalAction: Codable, Equatable, Sendable {
    public let approvalId: UUID
    public let decision: ApprovalDecision
    public let decidedAt: Date

    public init(approvalId: UUID, decision: ApprovalDecision, decidedAt: Date = Date()) {
        self.approvalId = approvalId
        self.decision = decision
        self.decidedAt = decidedAt
    }
}

public struct AppGroupBridge: Sendable {
    public static let defaultGroupId = "group.cc.dot.ohmydive"
    public static let extensionCommandDarwinNotification = "cc.dot.ohmydive.extensionCommand"
    public static let metricsFilename = "broadcast-metrics.json"
    public static let activityFilename = "live-activity.json"
    public static let approvalFilename = "approval-decision.json"
    public static let stopSignalFilename = "stop-signal.json"

    private let baseDirectory: URL

    public init(groupIdentifier: String = AppGroupBridge.defaultGroupId) {
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) {
            self.baseDirectory = container
        } else {
            self.baseDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("OhMyDiveAppGroup-\(groupIdentifier)", isDirectory: true)
        }
    }

    public init(directory: URL) {
        self.baseDirectory = directory
    }

    private func fileURL(_ name: String) -> URL {
        baseDirectory.appendingPathComponent(name)
    }

    private func writeAtomic<T: Encodable>(_ value: T, to filename: String) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: fileURL(filename), options: [.atomic])
    }

    private func read<T: Decodable>(_ type: T.Type, from filename: String) -> T? {
        guard let data = try? Data(contentsOf: fileURL(filename)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    public func saveBroadcastMetrics(_ metrics: ScreenShareMetrics) throws {
        try writeAtomic(metrics, to: Self.metricsFilename)
    }

    public func loadBroadcastMetrics() -> ScreenShareMetrics? {
        read(ScreenShareMetrics.self, from: Self.metricsFilename)
    }

    public func saveLiveActivity(_ snapshot: SharedLiveActivitySnapshot) throws {
        try writeAtomic(snapshot, to: Self.activityFilename)
    }

    public func loadLiveActivity() -> SharedLiveActivitySnapshot? {
        read(SharedLiveActivitySnapshot.self, from: Self.activityFilename)
    }

    public func writeApprovalDecision(_ decision: SharedApprovalAction) throws {
        try writeAtomic(decision, to: Self.approvalFilename)
        Self.postExtensionCommandNotification()
    }

    public func consumeApprovalDecision() -> SharedApprovalAction? {
        guard let action = read(SharedApprovalAction.self, from: Self.approvalFilename) else { return nil }
        try? FileManager.default.removeItem(at: fileURL(Self.approvalFilename))
        return action
    }

    public func signalStop() throws {
        try writeAtomic(["stoppedAt": Date().timeIntervalSince1970], to: Self.stopSignalFilename)
        Self.postExtensionCommandNotification()
    }

    public func consumeStopSignal() -> Bool {
        let url = fileURL(Self.stopSignalFilename)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }

    public static func postExtensionCommandNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(extensionCommandDarwinNotification as CFString),
            nil,
            nil,
            true
        )
    }
}
