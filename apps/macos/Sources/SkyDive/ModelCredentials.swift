import Foundation

/// Read only at runtime. Never embed a developer key in the application bundle.
enum ModelCredentials {
    static var apiKey: String {
        ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
