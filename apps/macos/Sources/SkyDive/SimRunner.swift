import LiveHarness
import AppKit
import DiveCore
import Foundation

/// Fixture-based validation of the DeepSeek streaming fast decision path: feeds fixture
/// screenshots + accessibility-control manifests through the real StreamedPlanner request,
/// without screen capture, accessibility permissions, or any synthetic input.
@MainActor
enum SimRunner {
    struct Manifest: Decodable {
        struct Screen: Decodable {
            let name: String
            let image: String
            let appName: String
            let windowTitle: String
            let url: String?
            let elements: [WindowElement]
            let history: [String]?
            let expected: String
            let expectConfirm: Bool?
        }
        let goal: String
        let screens: [Screen]
    }

    struct CheckResult: Codable {
        let name: String
        let pass: Bool
        let detail: String
        let latencyMs: Int
    }

    static var results: [CheckResult] = []

    static func run(directory: String, outPath: String?) async -> Bool {
        guard !ModelCredentials.apiKey.isEmpty else {
            print("SIM FAILED: set DEEPSEEK_API_KEY before running the simulator")
            return false
        }
        let dir = URL(fileURLWithPath: directory)
        results = []
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("sim.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            print("SIM FAILED: cannot read or decode \(dir.appendingPathComponent("sim.json").path)")
            return false
        }

        let session = URLSession(configuration: .ephemeral)
        print("SIM start: \(manifest.screens.count) screens")

        for screen in manifest.screens {
            let started = Int(Date().timeIntervalSince1970 * 1000)
            guard let jpeg = try? Data(contentsOf: dir.appendingPathComponent(screen.image)) else {
                record(screen.name, pass: false, detail: "missing image \(screen.image)", started: started, outPath: outPath)
                continue
            }
            let input = StepInput(
                goal: manifest.goal,
                mode: .act,
                appName: screen.appName,
                windowTitle: screen.windowTitle,
                elements: screen.elements,
                history: screen.history ?? [],
                plan: nil,
                reflectionHint: nil,
                memoryContext: nil,
                focusedField: nil,
                jpeg: jpeg
            )
            do {
                let body = try StreamedPlanner.buildStreamPayload(input: input, allowRethink: false)
                let req = StreamedPlanner.makeStreamRequest(body: body, apiKey: ModelCredentials.apiKey)
                let (bytes, response) = try await session.bytes(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    record(screen.name, pass: false, detail: "HTTP \(status)", started: started, outPath: outPath)
                    continue
                }
                var buffer = StreamedPlanner.LineBuffer()
                var actions: [AgentAction] = []
                var ttfaMs: Int?
                var doneReading = false
                for try await sseLine in bytes.lines {
                    switch StreamedPlanner.parseSSELine(sseLine) {
                    case .delta(let chunk):
                        for line in buffer.push(chunk) {
                            if let d = StreamedPlanner.parseLine(line, allowRethink: false),
                               case .action(let parsed, let ends) = d {
                                let action = parsed.filledLabel { id in screen.elements.first { $0.id == id }?.title }
                                if actions.isEmpty { ttfaMs = Int(Date().timeIntervalSince1970 * 1000) - started }
                                actions.append(action)
                                if ends || actions.count >= StreamedPlanner.callsPerStep { doneReading = true; break }
                            }
                        }
                    case .done:
                        if let trailing = buffer.flush(),
                           let d = StreamedPlanner.parseLine(trailing, allowRethink: false),
                           case .action(let parsed, _) = d, actions.isEmpty {
                            actions.append(parsed.filledLabel { id in screen.elements.first { $0.id == id }?.title })
                        }
                        doneReading = true
                    default:
                        break
                    }
                    if doneReading { break }
                }
                let first = actions.first
                let summary = actions.map(\.shortDescription).joined(separator: " → ")
                let ttfa = ttfaMs ?? (Int(Date().timeIntervalSince1970 * 1000) - started)

                switch screen.expected {
                case "click:2":
                    if let first, case .click(let id, _, _, _) = first, id == 2 {
                        let element = screen.elements.first { $0.id == 2 }
                        let verdict = SafetyPolicy.evaluate(action: first, element: element, appName: screen.appName, windowTitle: screen.windowTitle)
                        var confirmOK = true
                        if screen.expectConfirm == true {
                            if case .confirm = verdict { confirmOK = true } else { confirmOK = false }
                        }
                        record(screen.name, pass: confirmOK,
                               detail: "ttfa=\(ttfa)ms actions=[\(summary)] confirm=\(confirmOK) verdict=\(verdict)",
                               started: started, outPath: outPath)
                    } else {
                        record(screen.name, pass: false, detail: "expected click #2, got [\(summary)]", started: started, outPath: outPath)
                    }

                case "done":
                    if let first, case .done = first {
                        record(screen.name, pass: true, detail: "ttfa=\(ttfa)ms actions=[\(summary)]", started: started, outPath: outPath)
                    } else {
                        record(screen.name, pass: false, detail: "expected done, got [\(summary)]", started: started, outPath: outPath)
                    }

                case "target:1":
                    // First action should address the composer field (#1), e.g. click #1 or type #1 …
                    let hits1: Bool = {
                        guard let first else { return false }
                        switch first {
                        case .click(let id, _, _, _), .type(_, let id, _, _, _): return id == 1
                        default: return false
                        }
                    }()
                    record(screen.name, pass: hits1,
                           detail: "ttfa=\(ttfa)ms actions=[\(summary)]",
                           started: started, outPath: outPath)

                case "any":
                    record(screen.name, pass: !actions.isEmpty, detail: "ttfa=\(ttfa)ms actions=[\(summary)]", started: started, outPath: outPath)

                default:
                    record(screen.name, pass: false, detail: "unknown expectation \(screen.expected)", started: started, outPath: outPath)
                }
            } catch {
                record(screen.name, pass: false, detail: "stream failed: \(error.localizedDescription)", started: started, outPath: outPath)
            }
        }

        let allPass = results.allSatisfy(\.pass)
        let summary = results.map { r in
            "[\(r.pass ? "PASS" : "FAIL")] \(r.name) (\(r.latencyMs)ms) — \(r.detail)"
        }.joined(separator: "\n")
        print(summary)
        print(allPass ? "SIM RESULT: ALL PASS (\(results.count))" : "SIM RESULT: FAILURES (\(results.filter { !$0.pass }.count)/\(results.count))")

        if let outPath {
            let payload = results.map { ["name": $0.name, "pass": $0.pass, "detail": $0.detail, "latencyMs": $0.latencyMs] as [String: Any] }
            if let data = try? JSONSerialization.data(withJSONObject: ["allPass": allPass, "results": payload], options: [.prettyPrinted, .sortedKeys]) {
                try? FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: URL(fileURLWithPath: outPath))
            }
        }
        return allPass
    }

    private static func record(_ name: String, pass: Bool, detail: String, started: Int, outPath: String?) {
        let latency = Int(Date().timeIntervalSince1970 * 1000) - started
        results.append(CheckResult(name: name, pass: pass, detail: detail, latencyMs: latency))
        print("[\(pass ? "PASS" : "FAIL")] \(name) (\(latency)ms) — \(detail)")
    }
}
