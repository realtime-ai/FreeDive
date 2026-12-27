import AppKit
import DiveCore
import LiveHarness

/// AX handles and physical display coordinates are valid only on the observing device.
struct MacActionContext {
    static let profile = DeviceProfile(input: .native)
    let snapshot: AccessibilitySnapshot
    let windowFrame: CGRect
    let targetPID: pid_t
    let expectedYieldGen: UInt64?
    let isChainedStep: Bool
}

extension AccessibilitySnapshot {
    /// Only read after the capture session supplied a frame for this observation.
    var evidenceForCapturedFrame: ObservationEvidence {
        ObservationEvidence(hasImage: true, hasControls: !elements.isEmpty, inputAvailable: AXIsProcessTrusted())
    }
}

extension InputController: DeviceActionExecuting {
    func perform(_ action: AgentAction, in context: MacActionContext, validate: () throws -> Void) async throws {
        try await execute(action, snapshot: context.snapshot, windowFrame: context.windowFrame,
                          targetPID: context.targetPID, expectedYieldGen: context.expectedYieldGen,
                          isChainedStep: context.isChainedStep, validateTarget: validate)
    }

    /// Both streamed and structured continuations must take the same live probes.
    func checkContinuation(_ action: AgentAction, index: Int, previous: AgentAction?,
                           snapshot: AccessibilitySnapshot, pid: pid_t, appName: String,
                           windowTitle: String, hadModal: Bool) -> BurstBrakeVerdict {
        let front = NSWorkspace.shared.frontmostApplication
        let editable: Bool?
        switch action {
        case .type(_, nil, nil, nil, _), .replace(_, nil, nil, nil, _):
            editable = liveFocusedElementIsEditable(pid: pid)
        default: editable = nil
        }
        return BurstBrakeGuard.evaluate(BurstStepCheckInput(
            action: action, burstIndex: index, previousAction: previous,
            resolvedElementTitle: snapshot.element(id: action.requestedElementID)?.model.title,
            expectedAppPID: pid, selfPID: ProcessInfo.processInfo.processIdentifier,
            frontmostPID: front?.processIdentifier ?? 0, frontmostBundleID: front?.bundleIdentifier,
            frontmostAppName: front?.localizedName, expectedAppName: appName, windowTitle: windowTitle,
            liveFocusIsEditable: editable, newModalPopupAppeared: !hadModal && hasModalDialogOrSheet(pid: pid)
        ))
    }
}

extension MacCaptureSession {
    /// Called immediately before input, not at planning time.
    func validateTarget(_ action: AgentAction, rect: CGRect?, element: ResolvedElement?,
                        lockedWindow: CGWindowID?, observed: CapturedFrame) throws {
        try stream.requireActiveCapture()
        guard let rect else { return }
        if let lockedWindow {
            guard TargetGeometry.windowMatches(lockedWindow, rect: frame) else {
                throw Failure("锁定窗口位置或大小已改变，已停止操作。")
            }
        } else if CGDisplayIsActive(currentDisplayID) == 0 || CGDisplayBounds(currentDisplayID) != frame {
            throw CaptureStreamInterrupted(reason: "显示器布局已改变")
        }
        if let element, !TargetGeometry.matches(element) {
            throw TargetGeometry.Stale(reason: "AX 控件已移动或不可用")
        }
        if !action.isCanvasStroke {
            let point = CGPoint(x: rect.midX, y: rect.midY)
            guard let live = stream.latestLiveFrame,
                  TargetGeometry.unchanged(at: point, in: frame, from: observed.image, to: live.image) else {
                throw TargetGeometry.Stale(reason: "点击位置的画面已变化")
            }
        }
    }
}
