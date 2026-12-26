import CoreGraphics
import DiveCore
import LiveHarness

/// Device-local capture settings never enter the shared task policy.
struct MacCaptureSettings: Sendable {
    let changeRatioThreshold: Double
    let captureScope: CaptureScope
    let lastExternalPID: pid_t?
    var lockedWindowID: CGWindowID? { captureScope.lockedWindowID }
}

struct EngineConfig: Sendable {
    let policy: TaskPolicy
    let capture: MacCaptureSettings
}
