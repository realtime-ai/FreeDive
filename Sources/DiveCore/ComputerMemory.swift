import Foundation

/// A single local desktop observation or executed action stored in SkyDive's Computer Memory.
public struct MemoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let appName: String
    public let windowTitle: String
    public let screenHash: UInt64
    public let visibleText: String
    public let goal: String?
    public let actionSummary: String?
    public let outcome: String?

    public init(id: UUID = UUID(), timestamp: Date = Date(), appName: String,
                windowTitle: String, screenHash: UInt64 = 0, visibleText: String,
                goal: String? = nil, actionSummary: String? = nil, outcome: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.appName = appName
        self.windowTitle = windowTitle
        self.screenHash = screenHash
        self.visibleText = visibleText
        self.goal = goal
        self.actionSummary = actionSummary
        self.outcome = outcome
    }
}

/// Persistent local Computer Memory (JSONL on disk, zero cloud sync).
/// Records concise cross-app window/AX context and actions, redacts obvious secrets,
/// and supports time-aware + keyword recall for Fast Actor and Async Slow Reflector.
public final class ComputerMemory: @unchecked Sendable {
    private let lock = NSLock()
    private let storageURL: URL?
    private let maxEntries: Int
    private var entries: [MemoryEntry] = []

    public init(storageURL: URL? = nil, maxEntries: Int = 800) {
        self.storageURL = storageURL
        self.maxEntries = max(20, maxEntries)
        if let storageURL {
            self.entries = Self.load(from: storageURL, maxEntries: self.maxEntries)
        }
    }

    public static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("SkyDive", isDirectory: true)
            .appendingPathComponent("computer-memory.jsonl")
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public func recent(limit: Int = 10) -> [MemoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return Array(entries.suffix(max(0, limit)).reversed())
    }

    /// Records a new desktop memory entry with deduplication and secret redaction.
    @discardableResult
    public func record(
        appName: String,
        windowTitle: String,
        screenHash: UInt64 = 0,
        visibleText: String,
        goal: String? = nil,
        actionSummary: String? = nil,
        outcome: String? = nil,
        at timestamp: Date = Date()
    ) -> Bool {
        let cleanApp = Self.truncate(Self.redactSecrets(appName), limit: 60)
        let cleanTitle = Self.truncate(Self.redactSecrets(windowTitle), limit: 120)
        let cleanVisible = Self.truncate(Self.redactSecrets(visibleText), limit: 360)
        let cleanGoal = goal.map { Self.truncate(Self.redactSecrets($0), limit: 160) }
        let cleanAction = actionSummary.map { Self.truncate(Self.redactSecrets($0), limit: 160) }
        let cleanOutcome = outcome.map { Self.truncate(Self.redactSecrets($0), limit: 180) }

        guard !cleanApp.isEmpty || !cleanTitle.isEmpty || !cleanVisible.isEmpty || cleanAction != nil else {
            return false
        }

        let entry = MemoryEntry(
            timestamp: timestamp,
            appName: cleanApp,
            windowTitle: cleanTitle,
            screenHash: screenHash,
            visibleText: cleanVisible,
            goal: cleanGoal,
            actionSummary: cleanAction,
            outcome: cleanOutcome
        )

        lock.lock()
        defer { lock.unlock() }

        // Deduplicate rapid identical passive snapshots (same app/title/screen within 10s, no action).
        if cleanAction == nil, cleanOutcome == nil, let last = entries.last,
           last.appName == entry.appName,
           last.windowTitle == entry.windowTitle,
           last.screenHash == entry.screenHash,
           abs(entry.timestamp.timeIntervalSince(last.timestamp)) < 10 {
            return false
        }

        entries.append(entry)
        var needsRewrite = false
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
            needsRewrite = true
        }

        if let storageURL {
            if needsRewrite {
                Self.rewriteAll(entries, to: storageURL)
            } else {
                Self.append(entry, to: storageURL)
            }
        }
        return true
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        let url = storageURL
        lock.unlock()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Recalls relevant local memories combining optional explicit/inferred time bounds,
    /// keyword token overlap, and recency weighting.
    public func recall(
        query: String,
        appFilter: String? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = 5,
        now: Date = Date()
    ) -> [MemoryEntry] {
        guard limit > 0 else { return [] }
        let inferredSince = since ?? Self.inferTimeWindowStart(from: query, now: now)
        let tokens = Self.tokenize(query)

        lock.lock()
        let snapshot = entries
        lock.unlock()

        let filtered = snapshot.filter { entry in
            if let appFilter, !appFilter.isEmpty,
               !entry.appName.localizedCaseInsensitiveContains(appFilter) {
                return false
            }
            if let inferredSince, entry.timestamp < inferredSince { return false }
            if let until, entry.timestamp > until { return false }
            return true
        }

        guard !filtered.isEmpty else { return [] }

        let scored: [(entry: MemoryEntry, score: Double)] = filtered.map { entry in
            let ageSeconds = max(0, now.timeIntervalSince(entry.timestamp))
            // Smooth recency decay (half-life ~30 minutes)
            let recency = 1.0 / (1.0 + ageSeconds / 1800.0)

            var matchScore = 0.0
            if !tokens.isEmpty {
                let haystack = [
                    entry.appName, entry.windowTitle, entry.visibleText,
                    entry.goal ?? "", entry.actionSummary ?? "", entry.outcome ?? ""
                ].joined(separator: " ").lowercased()

                for token in tokens {
                    if haystack.contains(token) {
                        matchScore += token.count >= 2 ? 2.5 : 1.0
                    }
                }
            }
            let actionBonus = (entry.actionSummary != nil || entry.outcome != nil) ? 0.35 : 0.0
            return (entry, matchScore + recency + actionBonus)
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            return lhs.entry.timestamp > rhs.entry.timestamp
        }

        return Array(sorted.prefix(limit).map(\.entry))
    }

    public static func formatForPrompt(_ items: [MemoryEntry]) -> String {
        guard !items.isEmpty else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return items.map { entry in
            let time = formatter.string(from: entry.timestamp)
            var line = "[\(time)] \(entry.appName)"
            if !entry.windowTitle.isEmpty { line += " · \(entry.windowTitle)" }
            if let action = entry.actionSummary, !action.isEmpty {
                line += " | 动作: \(action)"
            }
            if let outcome = entry.outcome, !outcome.isEmpty {
                line += " | 结果: \(outcome)"
            }
            if !entry.visibleText.isEmpty {
                line += " | 摘要: \(truncate(entry.visibleText, limit: 110))"
            }
            return line
        }.joined(separator: "\n")
    }

    /// Infers a lookback cutoff date from common Chinese/English time expressions in user queries.
    public static func inferTimeWindowStart(from query: String, now: Date = Date()) -> Date? {
        let lower = query.lowercased()
        if lower.contains("刚才") || lower.contains("刚刚") || lower.contains("just now") {
            return now.addingTimeInterval(-15 * 60)
        }
        if lower.contains("半小时") || lower.contains("half hour") || lower.contains("30分钟") {
            return now.addingTimeInterval(-35 * 60)
        }
        if lower.contains("一小时") || lower.contains("1小时") || lower.contains("last hour") {
            return now.addingTimeInterval(-65 * 60)
        }
        if lower.contains("今天") || lower.contains("today") {
            return Calendar.current.startOfDay(for: now)
        }
        if lower.contains("昨天") || lower.contains("yesterday") {
            return Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: now))
        }
        return nil
    }

    /// Redacts common API key / Bearer token patterns before storing text locally.
    public static func redactSecrets(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"sk-[A-Za-z0-9_-]{12,}"#,
            #"Bearer\s+[A-Za-z0-9._-]{16,}"#,
            #"AIza[0-9A-Za-z_-]{20,}"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[REDACTED]")
            }
        }
        return text
    }

    private static func tokenize(_ query: String) -> [String] {
        let lower = query.lowercased()
        var tokens = Set<String>()
        // Extract ASCII words (>= 2 chars)
        let asciiWords = lower.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        for w in asciiWords where w.count >= 2 {
            tokens.insert(String(w))
        }
        // Extract CJK bigrams for Chinese recall without heavy NLP dependencies
        let cjkChars = lower.filter { ch in
            guard let scalar = ch.unicodeScalars.first else { return false }
            return (0x4E00...0x9FFF).contains(scalar.value)
        }
        let arr = Array(cjkChars)
        if arr.count >= 2 {
            for i in 0..<(arr.count - 1) {
                tokens.insert(String([arr[i], arr[i + 1]]))
            }
        } else if arr.count == 1 {
            tokens.insert(String(arr[0]))
        }
        return Array(tokens)
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private static func load(from url: URL, maxEntries: Int) -> [MemoryEntry] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded: [MemoryEntry] = []
        for line in content.split(whereSeparator: \.isNewline) {
            if let data = line.data(using: .utf8),
               let entry = try? decoder.decode(MemoryEntry.self, from: data) {
                loaded.append(entry)
            }
        }
        if loaded.count > maxEntries {
            loaded.removeFirst(loaded.count - maxEntries)
        }
        return loaded
    }

    private static func append(_ entry: MemoryEntry, to url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        if fm.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func rewriteAll(_ entries: [MemoryEntry], to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var output = Data()
        for entry in entries {
            if let data = try? encoder.encode(entry) {
                output.append(data)
                output.append(0x0A)
            }
        }
        try? output.write(to: url, options: .atomic)
    }
}
