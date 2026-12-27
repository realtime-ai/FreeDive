import AppKit
import Foundation
import IOKit.pwr_mgt

/// Holds macOS power assertions (`PreventUserIdleDisplaySleep` + App Nap prevention)
/// strictly for the lifetime of an active desktop automation run so long tasks do not
/// get killed by display sleep / screen lock. Guaranteed release on `release()` or `deinit`.
final class PowerAssertionGuard {
    private var displayAssertionID: IOPMAssertionID = 0
    private var hasDisplayAssertion = false
    private var processActivity: NSObjectProtocol?
    private let reason: String

    init(reason: String = "OhMyDive 正在持续执行桌面任务") {
        self.reason = reason
    }

    /// Acquires display/system idle sleep prevention. Safe to call multiple times (idempotent).
    @discardableResult
    func acquire() -> Bool {
        if processActivity == nil {
            processActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: reason
            )
        }
        guard !hasDisplayAssertion else { return true }
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        if status == kIOReturnSuccess {
            displayAssertionID = assertionID
            hasDisplayAssertion = true
            RunLogger.appendLine("POWER_ASSERTION acquired id=\(assertionID)")
            return true
        } else {
            RunLogger.appendLine("POWER_ASSERTION failed status=\(status)")
            return false
        }
    }

    /// Releases all held power assertions. Safe to call multiple times.
    func release() {
        if hasDisplayAssertion {
            IOPMAssertionRelease(displayAssertionID)
            RunLogger.appendLine("POWER_ASSERTION released id=\(displayAssertionID)")
            displayAssertionID = 0
            hasDisplayAssertion = false
        }
        if let activity = processActivity {
            ProcessInfo.processInfo.endActivity(activity)
            processActivity = nil
        }
    }

    deinit {
        release()
    }
}

/// Observes system wake and display parameter changes during a long task so the engine
/// knows when macOS may have silently invalidated an active `SCStream`.
@MainActor
final class DisplayHealthMonitor {
    private var observers: [NSObjectProtocol] = []
    private(set) var wakeOrDisplayChangeGeneration: UInt64 = 0
    private(set) var lastEventReason: String?

    func start(onEvent: @escaping @MainActor (String) -> Void) {
        stop()
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appCenter = NotificationCenter.default

        observers.append(wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.record("系统刚从休眠唤醒", onEvent: onEvent)
            }
        })
        observers.append(wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.record("显示器刚唤醒", onEvent: onEvent)
            }
        })
        observers.append(appCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.record("显示器配置发生变化", onEvent: onEvent)
            }
        })
    }

    private func record(_ reason: String, onEvent: @MainActor (String) -> Void) {
        wakeOrDisplayChangeGeneration &+= 1
        lastEventReason = reason
        onEvent(reason)
    }

    func stop() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appCenter = NotificationCenter.default
        for token in observers {
            wsCenter.removeObserver(token)
            appCenter.removeObserver(token)
        }
        observers.removeAll()
    }

    deinit {
        // Observers are removed via stop() in AgentEngine defer; keep deinit minimal for MainActor safety.
    }
}
