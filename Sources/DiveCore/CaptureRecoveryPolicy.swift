import Foundation

/// Pure recovery policy for ScreenCaptureKit interruptions and display topology changes
/// during long-running continuous tasks. Kept in `DiveCore` for deterministic unit testing.
public struct CaptureRecoveryPolicy: Sendable {
    public enum FailureClass: Equatable, Sendable {
        /// Recoverable transient error (e.g. display plug/unplug, wake from sleep, systemStoppedStream -3821).
        case recoverable(reason: String)
        /// Non-recoverable error (user explicitly clicked Stop Sharing, permission revoked, or locked window closed).
        case fatal(userMessage: String)
    }

    public enum Decision: Equatable, Sendable {
        case retry(attempt: Int, maxAttempts: Int, delayMs: Int, reason: String)
        case giveUp(userMessage: String)
    }

    public let maxConsecutiveAttempts: Int
    public let maxWindowRecoveries: Int
    public let windowDurationMs: Double
    public let baseDelayMs: Int
    public let maxDelayMs: Int

    public private(set) var consecutiveAttempts: Int = 0
    public private(set) var totalRecoveries: Int = 0
    private var recoveryTimestampsMs: [Double] = []

    public init(
        maxConsecutiveAttempts: Int = 4,
        maxWindowRecoveries: Int = 8,
        windowDurationMs: Double = 300_000,
        baseDelayMs: Int = 350,
        maxDelayMs: Int = 4_000
    ) {
        self.maxConsecutiveAttempts = max(1, maxConsecutiveAttempts)
        self.maxWindowRecoveries = max(1, maxWindowRecoveries)
        self.windowDurationMs = max(10_000, windowDurationMs)
        self.baseDelayMs = max(50, baseDelayMs)
        self.maxDelayMs = max(baseDelayMs, maxDelayMs)
    }

    /// Classifies a ScreenCaptureKit / capture failure into recoverable vs fatal.
    public static func classify(
        domain: String,
        code: Int,
        localizedDescription: String,
        hasScreenRecordingPermission: Bool,
        isLockedWindowGone: Bool = false
    ) -> FailureClass {
        if !hasScreenRecordingPermission {
            return .fatal(userMessage: "「屏幕录制」权限已失效，请在系统设置中重新授权后再继续。")
        }
        if isLockedWindowGone {
            return .fatal(userMessage: "锁定的目标窗口已关闭，无法继续采集画面。")
        }
        let isSC = domain.localizedCaseInsensitiveContains("SCStreamError") || domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
        if isSC {
            switch code {
            case -3817: // userStopped
                return .fatal(userMessage: "屏幕采集已由用户手动停止。")
            case -3801: // userDeclined
                return .fatal(userMessage: "屏幕录制授权被拒绝，已停止任务。")
            case -3821: // systemStoppedStream (sleep/wake, display reconfig, spaces switch)
                return .recoverable(reason: "系统中断屏幕采集流（-3821）")
            case -3808, -3815, -3818, -3819, -3820:
                return .recoverable(reason: "屏幕采集流临时异常（\(code)）")
            default:
                return .recoverable(reason: "屏幕采集异常（\(code)：\(localizedDescription)）")
            }
        }
        return .recoverable(reason: localizedDescription.isEmpty ? "采集流中断" : localizedDescription)
    }

    /// Computes whether another automatic stream rebuild should be attempted and how long to wait.
    public mutating func nextDecision(
        for failure: FailureClass,
        nowMs: Double
    ) -> Decision {
        switch failure {
        case .fatal(let msg):
            return .giveUp(userMessage: msg)

        case .recoverable(let reason):
            // Prune recovery history outside the sliding window.
            recoveryTimestampsMs.removeAll { (nowMs - $0) > windowDurationMs }

            if consecutiveAttempts >= maxConsecutiveAttempts {
                return .giveUp(userMessage: "屏幕采集流中断（\(reason)），连续自动重建 \(consecutiveAttempts) 次仍未恢复，已安全停止。")
            }
            if recoveryTimestampsMs.count >= maxWindowRecoveries {
                return .giveUp(userMessage: "屏幕采集流在短时间内频繁中断（\(recoveryTimestampsMs.count) 次），为避免持续异常已停止，请检查显示器连接或屏幕录制权限。")
            }

            consecutiveAttempts += 1
            recoveryTimestampsMs.append(nowMs)
            // Exponential backoff: base * 2^(attempt-1), capped at maxDelayMs.
            let factor = 1 << min(6, consecutiveAttempts - 1)
            let delay = min(maxDelayMs, baseDelayMs * factor)
            return .retry(
                attempt: consecutiveAttempts,
                maxAttempts: maxConsecutiveAttempts,
                delayMs: delay,
                reason: reason
            )
        }
    }

    /// Call once the rebuilt capture stream delivers a valid live frame.
    public mutating func markRecovered() {
        if consecutiveAttempts > 0 {
            totalRecoveries += 1
        }
        consecutiveAttempts = 0
    }
}
