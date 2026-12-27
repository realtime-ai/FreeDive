import AppKit
import SwiftUI

/// Persistent, live-reloaded hotword table shared between the Swift UI and VoiceRuntime.
@MainActor
final class HotwordStore: ObservableObject {
    static let shared = HotwordStore()

    static let defaultHotwords: [String] = [
        // Benchmark example hotwords
        "OhMyDive",
        "Excalidraw",
        "Raft",
        "Qwen",
        "GitHub",
        "Figma",
        "Notion",
        "Slack",
        "Cursor",
        "DeepSeek",
        "Cloudflare",
        "Vercel",
        "飞书",
        "腾讯会议",
        "通义千问",
        "钉钉",
        // User-requested additions
        "WeCom",
        "企微",
        "OpenAI",
        "Claude",
    ]

    let fileURL: URL
    @Published private(set) var hotwords: [String] = HotwordStore.defaultHotwords

    private struct Payload: Codable {
        var version: Int = 1
        var hotwords: [String]
    }

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else if let override = ProcessInfo.processInfo.environment["VOICE_HOTWORDS_FILE"],
                  !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.fileURL = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        } else {
            let appSupport = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/OhMyDive", isDirectory: true)
            self.fileURL = appSupport.appendingPathComponent("hotwords.json")
        }
        loadOrSeed()
    }

    static func normalize(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    static func parseInput(_ text: String) -> [String] {
        let separators = CharacterSet(charactersIn: "\r\n,，;；")
        return normalize(text.components(separatedBy: separators))
    }

    func reload() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            loadOrSeed()
            return
        }
        if let parsed = readFromDisk() {
            hotwords = parsed
        }
    }

    func add(from input: String) -> [String] {
        let added = Self.parseInput(input)
        guard !added.isEmpty else { return hotwords }
        let updated = Self.normalize(hotwords + added)
        save(updated)
        return updated
    }

    func remove(_ word: String) -> [String] {
        let target = word.lowercased()
        let updated = hotwords.filter { $0.lowercased() != target }
        save(updated)
        return updated
    }

    func resetToDefaults() -> [String] {
        let updated = Self.defaultHotwords
        save(updated)
        return updated
    }

    func syncFromRuntime(_ words: [String]) {
        let normalized = Self.normalize(words)
        if normalized != hotwords {
            hotwords = normalized
        }
    }

    func revealInFinder() {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            save(hotwords)
        }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    private func loadOrSeed() {
        if let parsed = readFromDisk() {
            hotwords = parsed
            return
        }
        hotwords = Self.defaultHotwords
        save(hotwords)
    }

    private func readFromDisk() -> [String]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        if fileURL.pathExtension.lowercased() == "txt",
           let text = String(data: data, encoding: .utf8) {
            let lines = text.components(separatedBy: .newlines).filter {
                let s = $0.trimmingCharacters(in: .whitespaces)
                return !s.isEmpty && !s.hasPrefix("#")
            }
            return Self.normalize(lines)
        }
        if let payload = try? JSONDecoder().decode(Payload.self, from: data) {
            return Self.normalize(payload.hotwords)
        }
        if let array = try? JSONDecoder().decode([String].self, from: data) {
            return Self.normalize(array)
        }
        return nil
    }

    private func save(_ words: [String]) {
        let normalized = Self.normalize(words)
        hotwords = normalized
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileURL.pathExtension.lowercased() == "txt" {
                let body = normalized.joined(separator: "\n") + (normalized.isEmpty ? "" : "\n")
                try body.write(to: fileURL, atomically: true, encoding: .utf8)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
                var data = try encoder.encode(Payload(version: 1, hotwords: normalized))
                data.append(10)
                try data.write(to: fileURL, options: .atomic)
            }
        } catch {
            // Keep in-memory state even if disk write fails in restricted test sandboxes.
        }
    }
}

struct HotwordEditorView: View {
    @ObservedObject var store: HotwordStore
    var asrEngineLabel: String
    var onCommit: ([String]) -> Void
    @State private var input = ""

    private let columns = [GridItem(.adaptive(minimum: 78), spacing: 6)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("语音热词表").font(.headline)
                Text("\(store.hotwords.count) 词")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.08), in: Capsule())
                Spacer()
                Button("文件") { store.revealInFinder() }
                    .font(.caption)
                    .help("在 Finder 中定位 hotwords.json")
                Button("恢复默认") {
                    onCommit(store.resetToDefaults())
                }
                .font(.caption)
            }

            HStack(spacing: 6) {
                Image(systemName: "cpu").font(.caption).foregroundStyle(.secondary)
                Text(asrEngineLabel).font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                TextField("添加热词（支持逗号或换行分隔，如 WeCom, Claude）", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit { addWords() }
                Button("添加") { addWords() }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .controlSize(.small)
            }

            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                    ForEach(store.hotwords, id: \.self) { word in
                        HStack(spacing: 4) {
                            Text(word)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Button {
                                onCommit(store.remove(word))
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除「\(word)」")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.primary.opacity(0.08), in: Capsule())
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 96, maxHeight: 170)

            Text("动态修改立即生效，无需重启语音引擎；也可直接编辑 hotwords.json。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { store.reload() }
    }

    private func addWords() {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let updated = store.add(from: trimmed)
        input = ""
        onCommit(updated)
    }
}
