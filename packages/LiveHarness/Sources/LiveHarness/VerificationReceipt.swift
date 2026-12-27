import Foundation

/// Parses structured `VERIFY:` verification lines emitted by compound Plan B scripts
/// so both the model and local policies have hard, machine-readable completion evidence.
public struct VerificationReceipt: Equatable, Sendable {
    public let summary: String
    public let rawLine: String

    public init(summary: String, rawLine: String) {
        self.summary = summary
        self.rawLine = rawLine
    }

    /// Extracts the last `VERIFY:` line from a shell output string (e.g. `exit=0 stdout=...VERIFY: ...`).
    public static func parse(from shellOutput: String?) -> VerificationReceipt? {
        guard let output = shellOutput, !output.isEmpty else { return nil }
        guard output.hasPrefix("exit=0") else { return nil }

        // Look for `VERIFY:` case-insensitively on any line or inline in stdout.
        let normalized = output.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var matched: String?
        for line in lines {
            if let range = line.range(of: "VERIFY:", options: .caseInsensitive) {
                let tail = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    matched = tail
                }
            }
        }
        guard let summary = matched else { return nil }
        return VerificationReceipt(summary: summary, rawLine: "VERIFY: \(summary)")
    }
}
