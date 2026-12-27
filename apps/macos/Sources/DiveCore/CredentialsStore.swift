import Foundation

/// Source of the active DeepSeek API key at runtime.
public enum CredentialSource: Equatable, Sendable {
    case environment
    case localFile
    case none
}

/// Manages runtime DeepSeek API credentials without ever embedding keys in the app bundle.
/// Priority: runtime `DEEPSEEK_API_KEY` environment variable -> user-only local JSON (`0600`).
public struct CredentialsStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = CredentialsStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("OhMyDive", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    private struct StoredPayload: Codable {
        let deepseekApiKey: String

        enum CodingKeys: String, CodingKey {
            case deepseekApiKey = "deepseek_api_key"
        }
    }

    public func loadLocalKey() -> String {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(StoredPayload.self, from: data) else {
            return ""
        }
        return payload.deepseekApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> (key: String, source: CredentialSource) {
        if let envKey = environment["DEEPSEEK_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return (envKey, .environment)
        }
        let local = loadLocalKey()
        if !local.isEmpty {
            return (local, .localFile)
        }
        return ("", .none)
    }

    public func saveLocalKey(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        if trimmed.isEmpty {
            if fm.fileExists(atPath: fileURL.path) {
                try fm.removeItem(at: fileURL)
            }
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(StoredPayload(deepseekApiKey: trimmed))
        try data.write(to: fileURL, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func clearLocalKey() throws {
        try saveLocalKey("")
    }
}
