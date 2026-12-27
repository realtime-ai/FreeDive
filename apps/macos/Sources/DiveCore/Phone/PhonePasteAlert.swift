import CoreGraphics
import Foundation

/// Strictly detects iOS's cross-app pasteboard confirmation alert triggered right after
/// OhMyDive injects text via `dtpasteboardd`, and locates the "允许粘贴 / Allow Paste" button.
///
/// Intentionally narrow: requires BOTH an explicit pasteboard alert prompt AND the exact
/// "允许粘贴 / Allow Paste" + negative companion button pair so it can never match
/// location, camera, notification, payment, deletion, or Face ID dialogs.
public enum PhonePasteAlert {
    // Compared against `PhoneTextLine.plain(...)`, which strips whitespace and lowercases.
    private static let allowButtons: Set<String> = [
        "允许粘贴",
        "allowpaste",
    ]

    private static let denyButtons: Set<String> = [
        "不允许粘贴",
        "don'tallowpaste",
        "dontallowpaste",
        "don’tallowpaste",
        "不允许",
        "don'tallow",
        "dontallow",
        "don’tallow",
    ]

    /// Returns the normalized (0...1) center of the "允许粘贴 / Allow Paste" button if
    /// `screen` unmistakably displays the iOS `dtpasteboardd` paste confirmation dialog.
    public static func allowButton(in screen: PhoneScreenText) -> CGPoint? {
        guard !screen.lines.isEmpty else { return nil }

        guard let allowLine = screen.lines.first(where: { allowButtons.contains(PhoneTextLine.plain($0.text)) }) else {
            return nil
        }

        // Must be paired with the companion deny button in the same iOS alert layout.
        let hasCompanionDeny = screen.lines.contains { line in
            guard denyButtons.contains(PhoneTextLine.plain(line.text)) else { return false }
            let dx = abs(line.center.x - allowLine.center.x)
            let dy = abs(line.center.y - allowLine.center.y)
            return dx <= 0.45 && dy <= 0.18
        }
        guard hasCompanionDeny else { return nil }

        // Must explicitly carry iOS's pasteboard prompt context (dtpasteboardd or paste-from wording).
        let joined = screen.joined.lowercased()
        let mentionsDaemon = joined.contains("dtpasteboard") || joined.contains("pasteboardd")
        let mentionsChinesePaste = joined.contains("粘贴") && (
            joined.contains("想要从") || joined.contains("想从") || joined.contains("来自") || joined.contains("从\"") || joined.contains("从“") || joined.contains("从「")
        )
        let mentionsEnglishPaste = joined.contains("would like to paste from") || joined.contains("paste from")
        guard mentionsDaemon || mentionsChinesePaste || mentionsEnglishPaste else {
            return nil
        }

        return allowLine.center
    }
}
