import Foundation
import Testing
@testable import DiveCore

struct PermissionDragSupportTests {
    @Test func resolvesActiveAppBundleOrApplicationsFallback() {
        let installed = URL(fileURLWithPath: "/Applications/OhMyDive.app")
        let devBinary = URL(fileURLWithPath: "/tmp/build/debug/SkyDive")
        let customBundle = URL(fileURLWithPath: "/tmp/Custom/OhMyDive.app")

        // Prefers running .app bundle when it exists.
        let direct = PermissionBundleResolver.resolveAppBundleURL(
            bundleURL: customBundle,
            fallbackURLs: [installed],
            fileExists: { $0 == customBundle.path || $0 == installed.path }
        )
        #expect(direct == customBundle.standardizedFileURL)

        // Falls back to /Applications/OhMyDive.app when running a raw SwiftPM executable.
        let fallback = PermissionBundleResolver.resolveAppBundleURL(
            bundleURL: devBinary,
            fallbackURLs: [installed],
            fileExists: { $0 == installed.path }
        )
        #expect(fallback == installed.standardizedFileURL)

        // Returns nil if neither exists.
        let missing = PermissionBundleResolver.resolveAppBundleURL(
            bundleURL: devBinary,
            fallbackURLs: [installed],
            fileExists: { _ in false }
        )
        #expect(missing == nil)
    }

    @Test func settingsAnchorsAndPostDragRestartLogic() {
        #expect(PermissionBundleResolver.screenRecordingSettingsURL.absoluteString.hasSuffix("Privacy_ScreenCapture"))
        #expect(PermissionBundleResolver.accessibilitySettingsURL.absoluteString.hasSuffix("Privacy_Accessibility"))

        // Before dragging, do not show post-drag restart CTA.
        #expect(!PermissionBundleResolver.shouldOfferPostDragRestart(
            screenRecordingGranted: false,
            screenRecordingNeedsRestart: false,
            didDragApp: false
        ))

        // Immediately after dragging while preflight is still cached false -> offer restart CTA.
        #expect(PermissionBundleResolver.shouldOfferPostDragRestart(
            screenRecordingGranted: false,
            screenRecordingNeedsRestart: false,
            didDragApp: true
        ))

        // Live preflight flip -> also offer restart CTA.
        #expect(PermissionBundleResolver.shouldOfferPostDragRestart(
            screenRecordingGranted: true,
            screenRecordingNeedsRestart: true,
            didDragApp: false
        ))

        // Already granted on startup -> no restart needed.
        #expect(!PermissionBundleResolver.shouldOfferPostDragRestart(
            screenRecordingGranted: true,
            screenRecordingNeedsRestart: false,
            didDragApp: true
        ))
    }
}
