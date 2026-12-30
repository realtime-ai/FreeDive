import Foundation
#if canImport(Security)
import Security
#endif

/// 安全密钥存储抽象（真机默认走 Apple Keychain，单测使用内存桩隔离）。
public protocol SecretStoring: Sendable {
    func loadSecret(account: String) -> String?
    func saveSecret(_ value: String, account: String) throws
    func deleteSecret(account: String) throws
}

public enum SecretStoreError: Error, LocalizedError, Equatable, Sendable {
    case keychainFailure(Int32)

    public var errorDescription: String? {
        switch self {
        case let .keychainFailure(status):
            return "系统钥匙串读写失败（OSStatus \(status)）。"
        }
    }
}

/// 基于 Apple Security Framework 的设备级加密钥匙串存储（不备份到 iCloud，仅本机解锁后可读）。
public struct KeychainSecretStore: SecretStoring {
    public let service: String

    public init(service: String = "cc.dot.ohmydive.secrets") {
        self.service = service
    }

    public func loadSecret(account: String) -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
        #else
        return nil
        #endif
    }

    public func saveSecret(_ value: String, account: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteSecret(account: account)
            return
        }
        #if canImport(Security)
        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes { addQuery[k] = v }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SecretStoreError.keychainFailure(addStatus)
            }
            return
        }
        throw SecretStoreError.keychainFailure(updateStatus)
        #endif
    }

    public func deleteSecret(account: String) throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychainFailure(status)
        }
        #endif
    }
}

/// 进程内隔离密钥桩（供单元测试与预览模式使用，不污染本机钥匙串）。
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func loadSecret(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let value = storage[account]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    public func saveSecret(_ value: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = trimmed
        }
    }

    public func deleteSecret(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}

/// 需要跨重启持久化的非敏感应用配置快照。
public struct PersistedAppPreferences: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var hasAcceptedScreenPrivacyConsent: Bool
    public var cloudConfig: CloudConfig
    public var aiConfig: AIConfig
    public var safetyLevel: SafetyLevel
    public var textInputStrategy: TextInputStrategy
    public var touchMode: HIDTouchMode
    public var darkThemePreferred: Bool
    public var customSkills: [SkillItem]

    public init(
        schemaVersion: Int = PersistedAppPreferences.currentSchemaVersion,
        hasAcceptedScreenPrivacyConsent: Bool = false,
        cloudConfig: CloudConfig = CloudConfig(),
        aiConfig: AIConfig = AIConfig(),
        safetyLevel: SafetyLevel = .highRiskOnly,
        textInputStrategy: TextInputStrategy = .hidUnicode,
        touchMode: HIDTouchMode = .digitizer0x0D,
        darkThemePreferred: Bool = true,
        customSkills: [SkillItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.hasAcceptedScreenPrivacyConsent = hasAcceptedScreenPrivacyConsent
        self.cloudConfig = cloudConfig
        self.aiConfig = aiConfig
        self.safetyLevel = safetyLevel
        self.textInputStrategy = textInputStrategy
        self.touchMode = touchMode
        self.darkThemePreferred = darkThemePreferred
        self.customSkills = customSkills
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case hasAcceptedScreenPrivacyConsent
        case cloudConfig
        case aiConfig
        case safetyLevel
        case textInputStrategy
        case touchMode
        case darkThemePreferred
        case customSkills
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.hasAcceptedScreenPrivacyConsent = try c.decodeIfPresent(Bool.self, forKey: .hasAcceptedScreenPrivacyConsent) ?? false
        self.cloudConfig = try c.decodeIfPresent(CloudConfig.self, forKey: .cloudConfig) ?? CloudConfig()
        self.aiConfig = try c.decodeIfPresent(AIConfig.self, forKey: .aiConfig) ?? AIConfig()
        self.safetyLevel = try c.decodeIfPresent(SafetyLevel.self, forKey: .safetyLevel) ?? .highRiskOnly
        self.textInputStrategy = try c.decodeIfPresent(TextInputStrategy.self, forKey: .textInputStrategy) ?? .hidUnicode
        self.touchMode = try c.decodeIfPresent(HIDTouchMode.self, forKey: .touchMode) ?? .digitizer0x0D
        self.darkThemePreferred = try c.decodeIfPresent(Bool.self, forKey: .darkThemePreferred) ?? true
        self.customSkills = try c.decodeIfPresent([SkillItem].self, forKey: .customSkills) ?? []
    }
}

public protocol PreferencesStoring: Sendable {
    func load() -> PersistedAppPreferences?
    func save(_ preferences: PersistedAppPreferences)
}

public final class UserDefaultsPreferencesStore: PreferencesStoring, @unchecked Sendable {
    public static let storageKey = "cc.dot.ohmydive.app_preferences.v1"
    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private func resolveDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public func load() -> PersistedAppPreferences? {
        guard let data = resolveDefaults().data(forKey: Self.storageKey) else { return nil }
        return try? JSONDecoder().decode(PersistedAppPreferences.self, from: data)
    }

    public func save(_ preferences: PersistedAppPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        resolveDefaults().set(data, forKey: Self.storageKey)
    }
}

public final class InMemoryPreferencesStore: PreferencesStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: PersistedAppPreferences?

    public init(initial: PersistedAppPreferences? = nil) {
        self.snapshot = initial
    }

    public func load() -> PersistedAppPreferences? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    public func save(_ preferences: PersistedAppPreferences) {
        lock.lock()
        defer { lock.unlock() }
        snapshot = preferences
    }
}
