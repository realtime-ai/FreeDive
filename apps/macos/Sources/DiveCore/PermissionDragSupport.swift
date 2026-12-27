import Foundation

/// Resolves the `.app` bundle URL that users can drag directly into macOS System Settings
/// (`Privacy & Security → Screen & System Audio Recording` / `Accessibility`).
public enum PermissionBundleResolver {
    public static let screenRecordingSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )!
    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    public static func resolveAppBundleURL(
        bundleURL: URL = Bundle.main.bundleURL,
        fallbackURLs: [URL] = [URL(fileURLWithPath: "/Applications/OhMyDive.app")],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        if bundleURL.pathExtension.lowercased() == "app", fileExists(bundleURL.path) {
            return bundleURL.standardizedFileURL
        }
        for candidate in fallbackURLs {
            if candidate.pathExtension.lowercased() == "app", fileExists(candidate.path) {
                return candidate.standardizedFileURL
            }
        }
        return nil
    }

    /// Because macOS caches `CGPreflightScreenCaptureAccess()` per process, dragging the `.app`
    /// into System Settings often requires restarting the app before preflight flips to `true`.
    public static func shouldOfferPostDragRestart(
        screenRecordingGranted: Bool,
        screenRecordingNeedsRestart: Bool,
        didDragApp: Bool
    ) -> Bool {
        if screenRecordingNeedsRestart { return true }
        return !screenRecordingGranted && didDragApp
    }
}
