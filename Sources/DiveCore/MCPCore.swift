import CryptoKit
import Foundation

// MARK: - Protocol Constants

public enum MCPProtocol {
    public static let serverName = "ohmydive"
    public static let serverVersion = "0.9.3"
    public static let protocolVersion = "2025-03-26"
    public static let defaultHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 18791

    public static let serverInstructions = """
    OhMyDive is a closed-loop macOS desktop execution agent. \
    Do NOT script macOS GUI clicks via AppleScript, osascript, or bash when you need to operate desktop apps. \
    Instead, delegate the whole desktop intent in plain language to `run_desktop_task` — OhMyDive observes the screen, \
    clicks, types, waits, and verifies internally, then returns a concise result. \
    Use `inspect_screen` when you only need to read what is currently on screen without changing anything, \
    and `stop_task` if you need to abort a running desktop task.
    """
}

// MARK: - AnyCodable JSON Value

public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): return v
        case .double(let v): return Int(v)
        default: return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public static func fromFoundation(_ any: Any) -> JSONValue {
        if any is NSNull { return .null }
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            if floor(n.doubleValue) == n.doubleValue && n.doubleValue >= Double(Int.min) && n.doubleValue <= Double(Int.max) {
                return .int(n.intValue)
            }
            return .double(n.doubleValue)
        }
        if let s = any as? String { return .string(s) }
        if let arr = any as? [Any] { return .array(arr.map(fromFoundation)) }
        if let dict = any as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[k] = fromFoundation(v) }
            return .object(out)
        }
        return .string(String(describing: any))
    }

    public func toFoundation() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .string(let v): return v
        case .array(let arr): return arr.map { $0.toFoundation() }
        case .object(let dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[k] = v.toFoundation() }
            return out
        }
    }

    public static func parse(data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return fromFoundation(obj)
    }

    public func serialize(pretty: Bool = false) throws -> Data {
        let opts: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try JSONSerialization.data(withJSONObject: toFoundation(), options: opts)
    }
}

// MARK: - Tool Catalog (Minimal Closed-Loop Surface)

public enum MCPToolName: String, CaseIterable, Sendable {
    case runDesktopTask = "run_desktop_task"
    case inspectScreen = "inspect_screen"
    case stopTask = "stop_task"
}

public enum MCPToolCatalog {
    public static var toolsJSON: [JSONValue] {
        [
            .object([
                "name": .string(MCPToolName.runDesktopTask.rawValue),
                "description": .string(
                    "Execute a complete macOS desktop GUI task inside OhMyDive's closed-loop agent " +
                    "(screen capture, UI inspection, clicking, typing, waiting, and verification). " +
                    "Prefer this tool over AppleScript or bash whenever operating macOS apps (e.g. Calculator, Notes, " +
                    "Numbers, Keynote, Safari, WeChat, Finder). Pass a clear plain-language goal and optional target app/context; " +
                    "OhMyDive handles all intermediate steps internally and returns the final result summary."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("goal")]),
                    "properties": .object([
                        "goal": .object([
                            "type": .string("string"),
                            "description": .string("Plain-language instruction describing what to accomplish on the macOS desktop (e.g. 'Open Calculator and compute 12 * 34 + 5, then report the result').")
                        ]),
                        "app": .object([
                            "type": .string("string"),
                            "description": .string("Optional target macOS app name or bundle ID (e.g. 'Calculator', 'com.apple.calculator', 'Notes').")
                        ]),
                        "context": .object([
                            "type": .string("string"),
                            "description": .string("Optional extra content or parameters needed for the task (e.g. text to paste, message content, or structured data).")
                        ]),
                        "max_steps": .object([
                            "type": .string("integer"),
                            "description": .string("Optional maximum execution steps (1-50, default 20).")
                        ]),
                        "include_screenshot": .object([
                            "type": .string("boolean"),
                            "description": .string("If true, attach a compressed JPEG screenshot of the final state (default false).")
                        ]),
                        "wait_if_busy": .object([
                            "type": .string("boolean"),
                            "description": .string("If true (default), wait in queue if another desktop task is running; if false, fail immediately with task_busy.")
                        ]),
                        "interrupt_if_busy": .object([
                            "type": .string("boolean"),
                            "description": .string("If true, immediately stop any currently running desktop task and cancel its in-flight LLM requests, then start this new goal right away (mid-task modification).")
                        ]),
                        "continue_conversation": .object([
                            "type": .string("boolean"),
                            "description": .string("If true, keep multi-turn conversation history and prior LLM context from previous turns; if false (default), start a clean turn.")
                        ])
                    ])
                ])
            ]),
            .object([
                "name": .string(MCPToolName.inspectScreen.rawValue),
                "description": .string(
                    "Read-only snapshot of the macOS desktop or a specific app window: returns the active app/window title, " +
                    "open windows list, visible UI text/elements, and an optional compressed screenshot. " +
                    "Performs zero clicks or keyboard input."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "app": .object([
                            "type": .string("string"),
                            "description": .string("Optional app name or bundle ID to inspect. Omit to inspect the current active external window.")
                        ]),
                        "include_screenshot": .object([
                            "type": .string("boolean"),
                            "description": .string("Whether to attach a JPEG screenshot (default true).")
                        ]),
                        "max_width": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum screenshot width in pixels (320-1920, default 1024).")
                        ]),
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("Optional focus keywords to prioritize relevant UI elements in the text summary.")
                        ])
                    ])
                ])
            ]),
            .object([
                "name": .string(MCPToolName.stopTask.rawValue),
                "description": .string(
                    "Immediately abort the currently running OhMyDive desktop task (preserving any already-completed steps)."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "reason": .object([
                            "type": .string("string"),
                            "description": .string("Optional reason shown in the OhMyDive panel and logs.")
                        ])
                    ])
                ])
            ])
        ]
    }
}

// MARK: - Client Identity Resolution (WorkBuddy + Generic MCP Agents)

public struct MCPClientIdentity: Equatable, Sendable {
    public let name: String
    public let sessionId: String?
    public let isNewSession: Bool

    public init(name: String, sessionId: String?, isNewSession: Bool) {
        self.name = name
        self.sessionId = sessionId
        self.isNewSession = isNewSession
    }
}

public final class MCPClientResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: String] = [:]
    private var sessionOrder: [String] = []
    private var lastClient: String?
    private let maxSessions = 200

    private static let genericUAPrefixes = ["node", "undici", "curl", "python", "axios", "got", "fetch", "mozilla", "swift"]
    private static let selfNames: Set<String> = ["ohmydive", "skydive"]

    public init() {}

    public static func userAgentToken(from headers: [String: String]) -> String? {
        guard let ua = headerValue(headers, "user-agent")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ua.isEmpty else { return nil }
        let token = ua.split(whereSeparator: { $0 == " " || $0 == "(" || $0 == "\t" }).first.map(String.init) ?? ""
        guard !token.isEmpty else { return nil }
        let lower = token.lowercased()
        for prefix in genericUAPrefixes {
            if lower == prefix || lower.hasPrefix(prefix + "/") { return nil }
        }
        return String(token.prefix(60))
    }

    public static func headerValue(_ headers: [String: String], _ name: String) -> String? {
        let target = name.lowercased()
        for (k, v) in headers where k.lowercased() == target {
            return v
        }
        return nil
    }

    public func resolve(headers: [String: String], queryClient: String?, initClientName: String?, tokenName: String?) -> MCPClientIdentity {
        lock.lock()
        defer { lock.unlock() }

        if let explicit = (Self.headerValue(headers, "x-ohmydive-client") ?? queryClient)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            let name = String(explicit.prefix(60))
            lastClient = name
            return MCPClientIdentity(name: name, sessionId: Self.headerValue(headers, "mcp-session-id"), isNewSession: false)
        }

        if let rawInit = initClientName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawInit.isEmpty {
            let clipped = String(rawInit.prefix(60))
            // WorkBuddy sends the server name as clientInfo.name while identifying itself in User-Agent.
            let name = Self.selfNames.contains(clipped.lowercased())
                ? (Self.userAgentToken(from: headers) ?? tokenName ?? clipped)
                : clipped
            let sid = UUID().uuidString.lowercased()
            sessions[sid] = name
            sessionOrder.append(sid)
            if sessionOrder.count > maxSessions, let oldest = sessionOrder.first {
                sessionOrder.removeFirst()
                sessions.removeValue(forKey: oldest)
            }
            lastClient = name
            return MCPClientIdentity(name: name, sessionId: sid, isNewSession: true)
        }

        if let sid = Self.headerValue(headers, "mcp-session-id"), let known = sessions[sid] {
            lastClient = known
            return MCPClientIdentity(name: known, sessionId: sid, isNewSession: false)
        }

        if let ua = Self.userAgentToken(from: headers) {
            lastClient = ua
            return MCPClientIdentity(name: ua, sessionId: Self.headerValue(headers, "mcp-session-id"), isNewSession: false)
        }

        if let tokenName, !tokenName.isEmpty {
            lastClient = tokenName
            return MCPClientIdentity(name: tokenName, sessionId: Self.headerValue(headers, "mcp-session-id"), isNewSession: false)
        }

        return MCPClientIdentity(name: lastClient ?? "unknown", sessionId: Self.headerValue(headers, "mcp-session-id"), isNewSession: false)
    }

    public func removeSession(_ sid: String) {
        lock.lock()
        defer { lock.unlock() }
        sessions.removeValue(forKey: sid)
        sessionOrder.removeAll { $0 == sid }
    }
}

// MARK: - Per-Client Token Store & HTTP Auth

public struct MCPTokenRecord: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let hash: String
    public let prefix: String
    public let allowedApps: [String]
    public let createdAt: String

    public init(id: String, name: String, hash: String, prefix: String, allowedApps: [String], createdAt: String) {
        self.id = id
        self.name = name
        self.hash = hash
        self.prefix = prefix
        self.allowedApps = allowedApps
        self.createdAt = createdAt
    }
}

public struct MCPTokenFile: Codable, Equatable, Sendable {
    public let version: Int
    public let tokens: [MCPTokenRecord]

    public init(version: Int = 1, tokens: [MCPTokenRecord]) {
        self.version = version
        self.tokens = tokens
    }
}

public enum MCPAuthResult: Equatable, Sendable {
    case allowedMaster
    case allowedLocalDefault
    case allowedClient(MCPTokenRecord)
    case denied(status: Int, code: String, message: String)
}

public final class MCPTokenStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()
    private var cachedMTime: Date?
    private var cachedSize: UInt64?
    private var cachedTokens: [MCPTokenRecord] = []

    public init(fileURL: URL = MCPTokenStore.defaultURL()) {
        self.fileURL = fileURL
    }

    public static func defaultURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".config/ohmydive/mcp-tokens.json")
    }

    public static func sha256Hex(_ secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    public func loadTokens() -> [MCPTokenRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            cachedTokens = []
            cachedMTime = nil
            cachedSize = nil
            return []
        }
        let mtime = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        if mtime == cachedMTime && size == cachedSize {
            return cachedTokens
        }
        guard let data = try? Data(contentsOf: fileURL),
              let parsed = try? JSONDecoder().decode(MCPTokenFile.self, from: data) else {
            cachedTokens = []
            return []
        }
        cachedMTime = mtime
        cachedSize = size
        cachedTokens = parsed.tokens
        return parsed.tokens
    }

    public func match(secret: String) -> MCPTokenRecord? {
        let hash = Self.sha256Hex(secret)
        for record in loadTokens() {
            if Self.constantTimeEquals(record.hash.lowercased(), hash) {
                return record
            }
        }
        return nil
    }
}

public enum MCPSecurityPolicy {
    public static func authorize(
        path: String,
        headers: [String: String],
        masterToken: String?,
        tokenStore: MCPTokenStore?
    ) -> MCPAuthResult {
        if let origin = MCPClientResolver.headerValue(headers, "origin"), !origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .denied(status: 403, code: "origin_forbidden", message: "Browser cross-origin requests are not accepted by the local MCP service.")
        }
        if path == "/health" {
            return .allowedLocalDefault
        }

        let authHeader = MCPClientResolver.headerValue(headers, "authorization")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bearer: String? = {
            guard let h = authHeader, !h.isEmpty else { return nil }
            let prefix = "bearer "
            if h.lowercased().hasPrefix(prefix) {
                return String(h.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return h
        }()

        let configuredMaster = masterToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMaster = (configuredMaster != nil && !configuredMaster!.isEmpty)

        if let secret = bearer {
            if hasMaster, let m = configuredMaster, MCPTokenStore.constantTimeEquals(secret, m) {
                return .allowedMaster
            }
            if let matched = tokenStore?.match(secret: secret) {
                if path != "/mcp" {
                    return .denied(status: 403, code: "token_scope_denied", message: "Client tokens may only access /mcp.")
                }
                return .allowedClient(matched)
            }
            return .denied(status: 401, code: "invalid_token", message: "Invalid or revoked bearer token.")
        }

        if hasMaster {
            return .denied(status: 401, code: "unauthorized", message: "Authorization bearer token is required.")
        }
        return .allowedLocalDefault
    }
}

// MARK: - External High-Risk App & Token Scope Guard

public struct MCPGuardRefusal: Equatable, Sendable {
    public let code: String
    public let message: String
    public let app: String?

    public init(code: String, message: String, app: String? = nil) {
        self.code = code
        self.message = message
        self.app = app
    }
}

public enum MCPExternalGuard {
    public enum HighRiskKind: String, Sendable {
        case passwordManager = "password_manager"
        case terminal = "terminal"
        case sensitive = "sensitive"
    }

    private struct Rule {
        let kind: HighRiskKind
        let displayName: String
        let aliases: [String]
    }

    private static let rules: [Rule] = [
        Rule(kind: .passwordManager, displayName: "Passwords", aliases: ["com.apple.passwords", "passwords", "密码", "密碼"]),
        Rule(kind: .passwordManager, displayName: "Keychain Access", aliases: ["com.apple.keychainaccess", "keychain access", "钥匙串访问", "鑰匙圈存取"]),
        Rule(kind: .passwordManager, displayName: "1Password", aliases: ["com.1password.1password", "1password", "1password 7"]),
        Rule(kind: .passwordManager, displayName: "Bitwarden", aliases: ["com.bitwarden.desktop", "bitwarden"]),
        Rule(kind: .passwordManager, displayName: "KeePassXC", aliases: ["org.keepassxc.keepassxc", "keepassxc", "keepass"]),
        Rule(kind: .terminal, displayName: "Terminal", aliases: ["com.apple.terminal", "terminal", "终端", "終端機"]),
        Rule(kind: .terminal, displayName: "iTerm2", aliases: ["com.googlecode.iterm2", "iterm", "iterm2"]),
        Rule(kind: .terminal, displayName: "Warp", aliases: ["dev.warp.warp-stable", "warp terminal"]),
        Rule(kind: .terminal, displayName: "Ghostty", aliases: ["com.mitchellh.ghostty", "ghostty"]),
        Rule(kind: .sensitive, displayName: "iPhone Mirroring", aliases: ["com.apple.screencontinuity", "iphone mirroring", "iphone 镜像"])
    ]

    public static func matchHighRisk(app: String) -> (kind: HighRiskKind, name: String)? {
        let normalized = normalizeAppIdentifier(app)
        guard !normalized.isEmpty else { return nil }
        for rule in rules {
            if rule.aliases.contains(normalized) {
                return (rule.kind, rule.displayName)
            }
        }
        return nil
    }

    /// Checks whether a natural-language desktop goal explicitly targets a high-risk app.
    public static func matchHighRiskInGoal(_ goal: String) -> (kind: HighRiskKind, name: String)? {
        let lower = goal.lowercased()
        for rule in rules {
            for alias in rule.aliases {
                if alias.count <= 2 {
                    // Chinese 2-char names like "终端", "密码" — require action context to avoid false positives like "输入密码"
                    if alias == "终端" || alias == "終端機" {
                        if lower.contains(alias) { return (rule.kind, rule.displayName) }
                    } else if alias == "密码" || alias == "密碼" {
                        if lower.contains("打开密码") || lower.contains("密码应用") || lower.contains("passwords app") {
                            return (rule.kind, rule.displayName)
                        }
                    }
                    continue
                }
                if containsWholePhrase(lower, phrase: alias) {
                    return (rule.kind, rule.displayName)
                }
            }
        }
        return nil
    }

    public static func normalizeAppIdentifier(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        if let slash = s.lastIndex(of: "/") {
            s = String(s[s.index(after: slash)...])
        }
        if s.hasSuffix(".app") {
            s = String(s.dropLast(4))
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func containsWholePhrase(_ haystack: String, phrase: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let isASCII = phrase.unicodeScalars.allSatisfy { $0.isASCII }
        if !isASCII {
            return haystack.contains(phrase)
        }
        let pattern = "(?<![a-z0-9._-])" + NSRegularExpression.escapedPattern(for: phrase) + "(?![a-z0-9._-])"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }

    public static func checkRunTask(goal: String, app: String?, token: MCPTokenRecord?) -> MCPGuardRefusal? {
        if let app, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let hit = matchHighRisk(app: app) {
                return MCPGuardRefusal(
                    code: "high_risk",
                    message: "Refused: \(hit.name) is a high-risk app (\(hit.kind.rawValue)). External MCP agents are not permitted to control terminals, password managers, or sensitive system apps.",
                    app: app
                )
            }
            if let token {
                let allowed = Set(token.allowedApps.map(normalizeAppIdentifier))
                let norm = normalizeAppIdentifier(app)
                if !allowed.contains("*") && !allowed.contains(norm) {
                    return MCPGuardRefusal(
                        code: "app_not_allowed",
                        message: "App \"\(app)\" is not allowed for token \"\(token.name)\".",
                        app: app
                    )
                }
            }
        } else if let token {
            let allowed = Set(token.allowedApps.map(normalizeAppIdentifier))
            if !allowed.contains("*") {
                return MCPGuardRefusal(
                    code: "app_required_for_scoped_token",
                    message: "Token \"\(token.name)\" is scoped to specific apps; please specify the `app` parameter.",
                    app: nil
                )
            }
        }

        if let hit = matchHighRiskInGoal(goal) {
            return MCPGuardRefusal(
                code: "high_risk",
                message: "Refused: task targets high-risk app \(hit.name) (\(hit.kind.rawValue)). External MCP agents are not permitted to control terminals or password managers.",
                app: hit.name
            )
        }
        return nil
    }

    public static func checkInspectScreen(app: String?, token: MCPTokenRecord?) -> MCPGuardRefusal? {
        if let app, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let hit = matchHighRisk(app: app), hit.kind == .passwordManager {
                return MCPGuardRefusal(
                    code: "high_risk",
                    message: "Refused: inspecting password manager \(hit.name) is blocked for external MCP agents.",
                    app: app
                )
            }
            if let token {
                let allowed = Set(token.allowedApps.map(normalizeAppIdentifier))
                if !allowed.contains("*") && !allowed.contains(normalizeAppIdentifier(app)) {
                    return MCPGuardRefusal(
                        code: "app_not_allowed",
                        message: "App \"\(app)\" is not allowed for token \"\(token.name)\".",
                        app: app
                    )
                }
            }
        }
        return nil
    }
}

// MARK: - Tool Execution Payloads & Results

public struct MCPRunTaskRequest: Equatable, Sendable {
    public let goal: String
    public let app: String?
    public let context: String?
    public let maxSteps: Int
    public let includeScreenshot: Bool
    public let waitIfBusy: Bool
    public let interruptIfBusy: Bool
    public let continueConversation: Bool
    public let clientName: String

    public init(
        goal: String,
        app: String?,
        context: String?,
        maxSteps: Int,
        includeScreenshot: Bool,
        waitIfBusy: Bool,
        interruptIfBusy: Bool = false,
        continueConversation: Bool = false,
        clientName: String
    ) {
        self.goal = goal
        self.app = app
        self.context = context
        self.maxSteps = maxSteps
        self.includeScreenshot = includeScreenshot
        self.waitIfBusy = waitIfBusy
        self.interruptIfBusy = interruptIfBusy
        self.continueConversation = continueConversation
        self.clientName = clientName
    }
}

public struct MCPInspectRequest: Equatable, Sendable {
    public let app: String?
    public let includeScreenshot: Bool
    public let maxWidth: Int
    public let query: String?
    public let clientName: String

    public init(app: String?, includeScreenshot: Bool, maxWidth: Int, query: String?, clientName: String) {
        self.app = app
        self.includeScreenshot = includeScreenshot
        self.maxWidth = maxWidth
        self.query = query
        self.clientName = clientName
    }
}

public struct MCPImageAttachment: Equatable, Sendable {
    public let base64Data: String
    public let mimeType: String
    public let width: Int
    public let height: Int

    public init(base64Data: String, mimeType: String = "image/jpeg", width: Int, height: Int) {
        self.base64Data = base64Data
        self.mimeType = mimeType
        self.width = width
        self.height = height
    }
}

public struct MCPToolOutcome: Equatable, Sendable {
    public let ok: Bool
    public let text: String
    public let structured: [String: JSONValue]
    public let image: MCPImageAttachment?
    public let errorCode: String?

    public init(ok: Bool, text: String, structured: [String: JSONValue], image: MCPImageAttachment? = nil, errorCode: String? = nil) {
        self.ok = ok
        self.text = text
        self.structured = structured
        self.image = image
        self.errorCode = errorCode
    }

    public func toMCPResultJSON() -> JSONValue {
        var content: [JSONValue] = [.object(["type": .string("text"), "text": .string(text)])]
        if let image {
            content.append(.object([
                "type": .string("text"),
                "text": .string("Screenshot: \(image.width)x\(image.height) px (\(image.mimeType)).")
            ]))
            content.append(.object([
                "type": .string("image"),
                "data": .string(image.base64Data),
                "mimeType": .string(image.mimeType)
            ]))
        }
        var sc = structured
        sc["ok"] = .bool(ok)
        if let errorCode { sc["error_code"] = .string(errorCode) }
        var result: [String: JSONValue] = [
            "content": .array(content),
            "structuredContent": .object(sc)
        ]
        if !ok {
            result["isError"] = .bool(true)
        }
        return .object(result)
    }
}

public protocol MCPToolExecuting: Sendable {
    func runDesktopTask(_ request: MCPRunTaskRequest) async -> MCPToolOutcome
    func inspectScreen(_ request: MCPInspectRequest) async -> MCPToolOutcome
    func stopTask(reason: String?, clientName: String) async -> MCPToolOutcome
}

// MARK: - JSON-RPC 2.0 Streamable HTTP Handler

public struct MCPHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public final class MCPProtocolHandler: @unchecked Sendable {
    public let resolver: MCPClientResolver
    public let executor: MCPToolExecuting
    public let auditLog: (@Sendable (String) -> Void)?

    public init(
        executor: MCPToolExecuting,
        resolver: MCPClientResolver = MCPClientResolver(),
        auditLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.executor = executor
        self.resolver = resolver
        self.auditLog = auditLog
    }

    public func handlePOST(
        body: Data,
        headers: [String: String],
        queryClient: String? = nil,
        token: MCPTokenRecord? = nil
    ) async -> MCPHTTPResponse {
        guard !body.isEmpty else {
            return jsonErrorResponse(status: 400, id: .null, code: -32600, message: "Empty JSON-RPC body")
        }
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parse(data: body)
        } catch {
            return jsonErrorResponse(status: 400, id: .null, code: -32700, message: "Parse error: invalid JSON")
        }

        let messages: [JSONValue]
        let isBatch: Bool
        if case .array(let arr) = parsed {
            guard !arr.isEmpty else {
                return jsonErrorResponse(status: 400, id: .null, code: -32600, message: "Empty JSON-RPC batch")
            }
            messages = arr
            isBatch = true
        } else if case .object = parsed {
            messages = [parsed]
            isBatch = false
        } else {
            return jsonErrorResponse(status: 400, id: .null, code: -32600, message: "Invalid JSON-RPC request")
        }

        let initClientName = extractInitClientName(from: messages)
        let identity = resolver.resolve(
            headers: headers,
            queryClient: queryClient,
            initClientName: initClientName,
            tokenName: token?.name
        )

        var responses: [JSONValue] = []
        for msg in messages {
            if let resp = await handleSingleMessage(msg, identity: identity, token: token) {
                responses.append(resp)
            }
        }

        var respHeaders: [String: String] = ["Content-Type": "application/json; charset=utf-8"]
        if let sid = identity.sessionId {
            respHeaders["mcp-session-id"] = sid
        }

        if responses.isEmpty {
            // Pure JSON-RPC notifications (e.g. notifications/initialized) return 202 Accepted with empty body.
            return MCPHTTPResponse(status: 202, headers: respHeaders, body: Data())
        }

        let payload: JSONValue = isBatch ? .array(responses) : responses[0]
        let data = (try? payload.serialize()) ?? Data("{}".utf8)
        return MCPHTTPResponse(status: 200, headers: respHeaders, body: data)
    }

    private func extractInitClientName(from messages: [JSONValue]) -> String? {
        for msg in messages {
            guard let obj = msg.objectValue,
                  obj["method"]?.stringValue == "initialize",
                  let params = obj["params"]?.objectValue,
                  let clientInfo = params["clientInfo"]?.objectValue,
                  let name = clientInfo["name"]?.stringValue else { continue }
            return name
        }
        return nil
    }

    private func handleSingleMessage(
        _ msg: JSONValue,
        identity: MCPClientIdentity,
        token: MCPTokenRecord?
    ) async -> JSONValue? {
        guard let obj = msg.objectValue,
              let method = obj["method"]?.stringValue else {
            return rpcError(id: .null, code: -32600, message: "Invalid Request: missing method")
        }

        let id = obj["id"] // nil => JSON-RPC notification
        let params = obj["params"]?.objectValue ?? [:]

        auditLog?("mcp method=\(method) client=\(identity.name) sid=\(identity.sessionId?.prefix(8) ?? "-")")

        if method.hasPrefix("notifications/") {
            return nil
        }

        guard let requestId = id else {
            return nil
        }

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"]?.stringValue ?? MCPProtocol.protocolVersion
            let negotiated = requestedVersion.isEmpty ? MCPProtocol.protocolVersion : requestedVersion
            return rpcResult(id: requestId, result: .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string(MCPProtocol.serverName),
                    "version": .string(MCPProtocol.serverVersion)
                ]),
                "instructions": .string(MCPProtocol.serverInstructions)
            ]))

        case "ping":
            return rpcResult(id: requestId, result: .object([:]))

        case "tools/list":
            return rpcResult(id: requestId, result: .object([
                "tools": .array(MCPToolCatalog.toolsJSON)
            ]))

        case "tools/call":
            let toolName = params["name"]?.stringValue ?? ""
            let args = params["arguments"]?.objectValue ?? [:]
            let outcome = await dispatchTool(name: toolName, args: args, identity: identity, token: token)
            return rpcResult(id: requestId, result: outcome.toMCPResultJSON())

        default:
            return rpcError(id: requestId, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func dispatchTool(
        name: String,
        args: [String: JSONValue],
        identity: MCPClientIdentity,
        token: MCPTokenRecord?
    ) async -> MCPToolOutcome {
        switch name {
        case MCPToolName.runDesktopTask.rawValue:
            let goal = (args["goal"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !goal.isEmpty else {
                return MCPToolOutcome(
                    ok: false,
                    text: "Invalid arguments: `goal` is required and must be a non-empty string.",
                    structured: ["error": .string("goal is required")],
                    errorCode: "invalid_arguments"
                )
            }
            let app = args["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedApp = (app?.isEmpty == false) ? app : nil
            if let refusal = MCPExternalGuard.checkRunTask(goal: goal, app: normalizedApp, token: token) {
                auditLog?("mcp tool=run_desktop_task client=\(identity.name) refused=\(refusal.code)")
                return MCPToolOutcome(
                    ok: false,
                    text: refusal.message,
                    structured: [
                        "error": .string(refusal.message),
                        "app": refusal.app.map(JSONValue.string) ?? .null
                    ],
                    errorCode: refusal.code
                )
            }
            let rawSteps = args["max_steps"]?.intValue ?? 20
            let req = MCPRunTaskRequest(
                goal: goal,
                app: normalizedApp,
                context: args["context"]?.stringValue,
                maxSteps: max(1, min(rawSteps, 50)),
                includeScreenshot: args["include_screenshot"]?.boolValue ?? false,
                waitIfBusy: args["wait_if_busy"]?.boolValue ?? true,
                interruptIfBusy: args["interrupt_if_busy"]?.boolValue ?? false,
                continueConversation: args["continue_conversation"]?.boolValue ?? false,
                clientName: identity.name
            )
            let t0 = Date()
            let outcome = await executor.runDesktopTask(req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            auditLog?("mcp tool=run_desktop_task client=\(identity.name) ok=\(outcome.ok) ms=\(ms)")
            return outcome

        case MCPToolName.inspectScreen.rawValue:
            let app = args["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedApp = (app?.isEmpty == false) ? app : nil
            if let refusal = MCPExternalGuard.checkInspectScreen(app: normalizedApp, token: token) {
                auditLog?("mcp tool=inspect_screen client=\(identity.name) refused=\(refusal.code)")
                return MCPToolOutcome(
                    ok: false,
                    text: refusal.message,
                    structured: [
                        "error": .string(refusal.message),
                        "app": refusal.app.map(JSONValue.string) ?? .null
                    ],
                    errorCode: refusal.code
                )
            }
            let rawWidth = args["max_width"]?.intValue ?? 1024
            let req = MCPInspectRequest(
                app: normalizedApp,
                includeScreenshot: args["include_screenshot"]?.boolValue ?? true,
                maxWidth: max(320, min(rawWidth, 1920)),
                query: args["query"]?.stringValue,
                clientName: identity.name
            )
            let t0 = Date()
            let outcome = await executor.inspectScreen(req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            auditLog?("mcp tool=inspect_screen client=\(identity.name) ok=\(outcome.ok) ms=\(ms)")
            return outcome

        case MCPToolName.stopTask.rawValue:
            let reason = args["reason"]?.stringValue
            let outcome = await executor.stopTask(reason: reason, clientName: identity.name)
            auditLog?("mcp tool=stop_task client=\(identity.name) ok=\(outcome.ok)")
            return outcome

        default:
            return MCPToolOutcome(
                ok: false,
                text: "Unknown tool: \(name). Available tools: run_desktop_task, inspect_screen, stop_task.",
                structured: ["error": .string("unknown tool \(name)")],
                errorCode: "unknown_tool"
            )
        }
    }

    private func rpcResult(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ])
    }

    private func rpcError(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ])
    }

    private func jsonErrorResponse(status: Int, id: JSONValue, code: Int, message: String) -> MCPHTTPResponse {
        let data = (try? rpcError(id: id, code: code, message: message).serialize()) ?? Data("{}".utf8)
        return MCPHTTPResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
    }
}
