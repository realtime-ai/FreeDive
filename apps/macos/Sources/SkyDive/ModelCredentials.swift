import Foundation
import DiveCore

/// Read only at runtime (env var -> user-only local file). Never embed a developer key in the app bundle.
enum ModelCredentials {
    private static let store = CredentialsStore()

    static var resolved: (key: String, source: CredentialSource) {
        store.resolve()
    }

    static var apiKey: String {
        resolved.key
    }

    static var source: CredentialSource {
        resolved.source
    }

    static var hasAPIKey: Bool {
        !apiKey.isEmpty
    }

    static var hasLocalSavedKey: Bool {
        !store.loadLocalKey().isEmpty
    }

    static var statusSummary: String {
        switch source {
        case .environment: return "已通过环境变量配置"
        case .localFile: return "已保存在本机"
        case .none: return "未配置"
        }
    }

    static func saveLocalAPIKey(_ raw: String) throws {
        try store.saveLocalKey(raw)
    }

    static func clearLocalAPIKey() throws {
        try store.clearLocalKey()
    }
}
