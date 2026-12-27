import AppKit
import ScreenCaptureKit
import DiveCore
import LiveHarness

/// One run owns one stream. All topology changes and restarts replace the stream here.
@MainActor
final class MacCaptureSession {
    typealias Target = (window: SCWindow?, display: SCDisplay, descriptor: WindowDescriptor, selfApp: SCRunningApplication?)
    private let settings: MacCaptureSettings
    private let mode: AgentMode
    private let overlay: ScreenOverlay
    private let logger: RunLogger
    private let emit: @MainActor (TaskEvent) -> Void
    private var captureRecovery = CaptureRecoveryPolicy()
    private(set) var currentDisplayID: CGDirectDisplayID
    private(set) var frame: CGRect
    private(set) var fullDisplay: Bool
    private(set) var stream: ScreenChangeStream

    init(target: Target, settings: MacCaptureSettings, mode: AgentMode, overlay: ScreenOverlay,
         logger: RunLogger, emit: @escaping @MainActor (TaskEvent) -> Void) {
        self.settings = settings
        self.mode = mode
        self.overlay = overlay
        self.logger = logger
        self.emit = emit
        fullDisplay = settings.lockedWindowID == nil
        frame = fullDisplay ? target.display.frame : target.descriptor.frame
        currentDisplayID = target.display.displayID
        stream = Self.makeStream(settings, emit)
    }

    private static func makeStream(_ settings: MacCaptureSettings, _ emit: @escaping @MainActor (TaskEvent) -> Void) -> ScreenChangeStream {
        ScreenChangeStream(pixelDeltaThreshold: 28, changedRatioThreshold: settings.changeRatioThreshold) { stats in
            Task { @MainActor in emit(.captureStats(stats)) }
        }
    }

    func start(_ target: Target) async throws {
        if !fullDisplay, let window = target.window {
            try await stream.start(window: window)
            overlay.showWindowBorder(quartzRect: window.frame, style: mode == .guide ? .guiding : .acting)
        } else {
            try await stream.start(display: target.display, excludingApp: target.selfApp)
        }
    }

    func stop() {
        let current = stream
        Task { await current.stop() }
    }

    func retargetDisplay(to newDisplay: SCDisplay, excludingApp: SCRunningApplication?, reason: String) async throws {
        logger.log("RETARGET display \(currentDisplayID) -> \(newDisplay.displayID) frame=\(newDisplay.frame) reason=\(reason)")
        await stream.stop()
        stream = Self.makeStream(settings, emit)
        currentDisplayID = newDisplay.displayID
        frame = newDisplay.frame
        try await stream.start(display: newDisplay, excludingApp: excludingApp)
    }

    func recover(from error: Error, reasonHint: String?, fallbackExternalPID: pid_t?,
                 goal: String, currentActiveAppName: String, takeoverReason: () -> String?) async throws {
        var initialHint = reasonHint
        var currentError: Error = error
        while true {
            try Task.checkCancellation()
            if let reason = takeoverReason() { throw UserInterruption(reason) }
            let hasPermission = CGPreflightScreenCaptureAccess()
            let interrupted = currentError as? CaptureStreamInterrupted
            let ns = currentError as NSError
            let domain = interrupted?.domain ?? ns.domain
            let code = interrupted?.code ?? ns.code
            let desc = initialHint ?? interrupted?.underlyingDescription ?? ns.localizedDescription
            initialHint = nil

            let failureClass = CaptureRecoveryPolicy.classify(
                domain: domain,
                code: code,
                localizedDescription: desc,
                hasScreenRecordingPermission: hasPermission,
                isLockedWindowGone: false
            )
            switch captureRecovery.nextDecision(for: failureClass, nowMs: monotonicMs()) {
            case .giveUp(let userMessage):
                logger.log("CAPTURE_RECOVER_GIVEUP msg=\(userMessage)")
                throw Failure(userMessage)
            case .retry(let attempt, let maxAttempts, let delayMs, let reason):
                logger.log("CAPTURE_RECOVER attempt=\(attempt)/\(maxAttempts) delayMs=\(delayMs) reason=\(reason)")
                emit(.observing("画面采集流中断（\(reason)），正在自动重建（第 \(attempt)/\(maxAttempts) 次）…", appName: currentActiveAppName))
                await stream.stop()
                try await Task.sleep(for: .milliseconds(delayMs))
                try Task.checkCancellation()
                if let reason = takeoverReason() { throw UserInterruption(reason) }

                do {
                    let resolvedTarget: Target
                    do {
                        resolvedTarget = try await WindowLocator.resolveCaptureTarget(
                            scope: settings.captureScope,
                            lastExternalPID: fallbackExternalPID,
                            goal: goal
                        )
                    } catch {
                        if case .window = settings.captureScope {
                            let fatal = CaptureRecoveryPolicy.classify(
                                domain: domain,
                                code: code,
                                localizedDescription: error.localizedDescription,
                                hasScreenRecordingPermission: CGPreflightScreenCaptureAccess(),
                                isLockedWindowGone: true
                            )
                            if case .giveUp(let msg) = captureRecovery.nextDecision(for: fatal, nowMs: monotonicMs()) {
                                throw Failure(msg)
                            }
                        }
                        logger.log("CAPTURE_RECOVER_FALLBACK_AUTO err=\(error.localizedDescription)")
                        resolvedTarget = try await WindowLocator.resolveCaptureTarget(
                            scope: .auto,
                            lastExternalPID: fallbackExternalPID,
                            goal: goal
                        )
                        fullDisplay = true
                    }

                    stream = Self.makeStream(settings, emit)
                    currentDisplayID = resolvedTarget.display.displayID
                    frame = fullDisplay ? resolvedTarget.display.frame : (resolvedTarget.window?.frame ?? resolvedTarget.display.frame)
                    try await start(resolvedTarget)
                    // Confirm the rebuilt stream is delivering live pixels before declaring success.
                    let verifyDeadline = monotonicMs() + 2200
                    while monotonicMs() < verifyDeadline {
                        try Task.checkCancellation()
                        if let reason = takeoverReason() { throw UserInterruption(reason) }
                        if let err = stream.lastError {
                            throw CaptureStreamInterrupted(error: err)
                        }
                        if stream.latestLiveFrame != nil {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    guard stream.latestLiveFrame != nil else {
                        throw CaptureStreamInterrupted(reason: "重建后未收到画面帧")
                    }
                    captureRecovery.markRecovered()
                    logger.log("CAPTURE_RECOVERED displayID=\(currentDisplayID) totalRecoveries=\(captureRecovery.totalRecoveries)")
                    emit(.observing("采集流已自动恢复，继续执行任务…", appName: currentActiveAppName))
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch let interrupt as UserInterruption {
                    throw interrupt
                } catch let fail as Failure {
                    throw fail
                } catch {
                    currentError = error
                }
            }
        }
    }

    func currentExternalContext(locked: WindowDescriptor?, fallbackPID: pid_t, fallbackRect: CGRect) -> (pid: pid_t, appName: String, windowTitle: String, windowRect: CGRect, activeWindowFrame: CGRect?) {
        Self.resolveExternalContext(locked: locked, fallbackPID: fallbackPID, fallbackRect: fallbackRect)
    }

    static func resolveExternalContext(locked: WindowDescriptor?, fallbackPID: pid_t, fallbackRect: CGRect) -> (pid: pid_t, appName: String, windowTitle: String, windowRect: CGRect, activeWindowFrame: CGRect?) {
        if let locked {
            return (locked.pid, locked.appName, locked.title, locked.frame, locked.frame)
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let activeApp: NSRunningApplication?
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            activeApp = front
        } else if fallbackPID > 0, fallbackPID != myPID {
            activeApp = NSRunningApplication(processIdentifier: fallbackPID)
        } else {
            activeApp = nil
        }

        if let app = activeApp {
            let pid = app.processIdentifier
            let appName = app.localizedName ?? app.bundleIdentifier ?? "当前应用"
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)
            let appAttrs = AccessibilityReader.readAttributes(axApp, [
                kAXFocusedWindowAttribute as String,
                kAXMainWindowAttribute as String
            ])
            let focusedWin: AXUIElement? = appAttrs[kAXFocusedWindowAttribute as String].flatMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
            }
            let mainWin: AXUIElement? = appAttrs[kAXMainWindowAttribute as String].flatMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
            }
            var title = ""
            var winFrame: CGRect?
            let winKeys = [kAXTitleAttribute as String, kAXPositionAttribute as String, kAXSizeAttribute as String]
            if let focusedWin {
                let wAttrs = AccessibilityReader.readAttributes(focusedWin, winKeys)
                title = (wAttrs[kAXTitleAttribute as String] as? String) ?? ""
                winFrame = AccessibilityReader.rectFromAttributes(wAttrs)
            }
            // If focused window was a tiny popup/dropdown (e.g. WeCom search list), use the main window's frame for crop.
            let isTooSmall = winFrame.map { $0.width < ActiveWindowCrop.minWindowWidth || $0.height < ActiveWindowCrop.minWindowHeight } ?? true
            if isTooSmall, let mainWin {
                let mAttrs = AccessibilityReader.readAttributes(mainWin, winKeys)
                if title.isEmpty { title = (mAttrs[kAXTitleAttribute as String] as? String) ?? "" }
                if let mFrame = AccessibilityReader.rectFromAttributes(mAttrs),
                   mFrame.width >= ActiveWindowCrop.minWindowWidth,
                   mFrame.height >= ActiveWindowCrop.minWindowHeight {
                    winFrame = mFrame
                }
            }
            // Fallback to CGWindowList when AX temporarily times out during sheet/dialog animations
            // so ActiveWindowCrop doesn't collapse to full-display blind clicking.
            if winFrame == nil,
               let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                for info in infoList {
                    guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                          (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                          let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
                    var rect = CGRect.zero
                    if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect),
                       rect.width >= ActiveWindowCrop.minWindowWidth,
                       rect.height >= ActiveWindowCrop.minWindowHeight {
                        winFrame = rect
                        if title.isEmpty, let cgTitle = info[kCGWindowName as String] as? String {
                            title = cgTitle
                        }
                        break
                    }
                }
            }
            return (pid, appName, title, fallbackRect, winFrame)
        }
        return (0, "桌面", "当前屏幕", fallbackRect, nil)
    }

    struct FrameWaitResult {
        let frame: CapturedFrame
        let timedOut: Bool
    }

    func nextSignificantFrame(
        lastRevision: Int,
        previousHash: UInt64?,
        postAction: Bool,
        afterTimestampMs: Double = 0,
        timeoutMs: Int
    ) async throws -> FrameWaitResult {
        try stream.requireActiveCapture()
        if let cached = stream.lastCapturedFrame, cached.revision > lastRevision, cached.receivedMs >= afterTimestampMs {
            return FrameWaitResult(frame: cached, timedOut: false)
        }
        let deadline = monotonicMs() + Double(timeoutMs)
        let settleFloor = monotonicMs() + (postAction ? 70 : 0)
        while monotonicMs() < deadline {
            try stream.requireActiveCapture()
            // Significant change (> threshold) captured AFTER the last action triggers immediately.
            if let cached = stream.lastCapturedFrame, cached.revision > lastRevision, cached.receivedMs >= afterTimestampMs {
                return FrameWaitResult(frame: cached, timedOut: false)
            }
            // After our own click/type, accept subtle real UI changes (>= 0.3% pixels) only from a post-action frame.
            if postAction, monotonicMs() >= settleFloor,
               let live = stream.latestLiveFrame,
               live.receivedMs >= afterTimestampMs,
               let previousHash,
               live.metrics.screenHash != previousHash,
               live.metrics.ratio >= 0.003 {
                return FrameWaitResult(frame: live, timedOut: false)
            }
            try await Task.sleep(for: .milliseconds(18))
        }
        try stream.requireActiveCapture()
        // Always fall back to the freshest live 8 FPS frame, never a stale pre-click frame.
        guard let live = stream.latestLiveFrame else {
            throw CaptureStreamInterrupted(reason: "8 FPS 画面采集超时，未收到有效画面帧")
        }
        let unchanged = (previousHash != nil && live.metrics.screenHash == previousHash)
        return FrameWaitResult(frame: live, timedOut: postAction && unchanged)
    }

    func waitForGuideOrScreenChange(
        baselineRevision: Int,
        manualAdvance: @escaping @MainActor () async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await manualAdvance()
            }
            group.addTask { [stream] in
                try? await Task.sleep(for: .milliseconds(450))
                while !Task.isCancelled {
                    if stream.lastError != nil { return }
                    if stream.currentRevision > baselineRevision {
                        try? await Task.sleep(for: .milliseconds(250))
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            await group.next()
            group.cancelAll()
        }
    }
}
