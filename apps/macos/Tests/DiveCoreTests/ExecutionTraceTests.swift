import Foundation
import LiveHarness
import Testing
@testable import DiveCore

@MainActor
struct ExecutionTraceTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-trace-\(UUID().uuidString)")
    }

    private func rows(at fileURL: URL) throws -> [[String: Any]] {
        let bytes = try Data(contentsOf: fileURL)
        #expect(bytes.last == 10)
        return try bytes.split(separator: 10).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        }
    }

    @Test func repeatedDigitAndMissAreSeparateAttemptsWithTimestamps() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ohmydive.jsonl")
        let trace = ExecutionTrace(fileURL: file, mode: .act)
        trace.beginStep(1)
        trace.frame(pid: 123, app: "Calculator", revision: 1, hash: 42, ageMs: 30, timedOut: false, controls: 15, axMs: 4)
        let nine = AgentAction.click(elementId: 3, x: nil, y: nil, label: "9")
        for route in [ExecutionTrace.Route.stream, .stream] {
            trace.decision(nine, route: route)
            try await trace.perform(nine, route: route, classify: { _ in .unknown }) {
                // Verify action.start is already flushed to disk BEFORE OS dispatch returns.
                let pending = try rows(at: file).last
                #expect(pending?["event"] as? String == "action.start")
                #expect((pending?["ts"] as? String)?.contains("T") == true)
                return .init(method: "ax-press", hit: "AXButton \"9\"")
            }
        }
        trace.endStep()
        trace.beginStep(2)
        trace.frame(pid: 123, app: "WeCom", revision: 1, hash: 42, ageMs: 2300, timedOut: true, controls: 16, axMs: 10)
        let undo = AgentAction.click(elementId: nil, x: 950, y: 755, label: "撤回")
        await trace.perform(undo, route: .followUp, classify: { _ in .unknown }) {
            .init(method: "ax-press", hit: "AXButton \"快速会议\"")
        }
        await trace.perform(.scroll(direction: .down, amount: 5, x: 500, y: 400), route: .stream, classify: { _ in .unknown }) {
            .init(method: "scroll-at")
        }
        await trace.perform(.keySequence(strokes: [KeyStroke(key: "9"), KeyStroke(key: "9"), KeyStroke(key: "*")]), route: .stream, classify: { _ in .unknown }) {
            .init(method: "key-seq(3)")
        }
        trace.skip(undo, reason: .loopStop)
        trace.finish(.failed)
        trace.finish(.completed)

        let events = try rows(at: file)
        #expect(events.compactMap { $0["seq"] as? Int } == Array(1...events.count))
        #expect(events.allSatisfy { $0["runID"] as? String == trace.runID })
        #expect(events.allSatisfy { ($0["ts"] as? String)?.contains("T") == true })
        let starts = events.filter { $0["event"] as? String == "action.start" }
        #expect(starts.compactMap { $0["step"] as? Int } == [1, 1, 2, 2, 2])
        #expect(starts.compactMap { $0["repeatPrevious"] as? Bool } == [false, true, false, false, false])
        #expect(starts[2]["x"] as? Int == 950)
        #expect(starts[3]["direction"] as? String == "down")
        #expect(starts[3]["amount"] as? Int == 5)
        #expect(starts[4]["keyCount"] as? Int == 3)
        let ends = events.filter { $0["event"] as? String == "action.end" }
        #expect(ends.compactMap { $0["actionID"] as? Int } == [1, 2, 3, 4, 5])
        #expect(ends.compactMap { $0["labelMatch"] as? Bool } == [true, true, false])
        #expect(ends.last?["method"] as? String == "key-seq")
        #expect(events.compactMap { $0["changed"] as? Bool } == [false])
        #expect(events.last?["reason"] as? String == "loopStop")
        #expect(events.last?["status"] as? String == "failed")
    }

    @Test func multipleRunsAppendChronologicallyIntoSingleUnifiedFile() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ohmydive.jsonl")

        let first = ExecutionTrace(fileURL: file, mode: .act)
        first.beginStep(1)
        first.decision(.openApp(name: "Calculator"), route: .local)
        first.finish(.completed)

        let second = ExecutionTrace(fileURL: file, mode: .guide)
        second.beginStep(1)
        second.decision(.point(elementId: 2, x: nil, y: nil, instruction: "secret"), route: .guide)
        second.observe(.completed("secret"))
        second.finish()

        #expect(first.runID != second.runID)
        // Still a single file in the directory (not split per task).
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files == ["ohmydive.jsonl"])

        let allEvents = try rows(at: file)
        let firstRunIDs = allEvents.filter { $0["runID"] as? String == first.runID }
        let secondRunIDs = allEvents.filter { $0["runID"] as? String == second.runID }
        #expect(firstRunIDs.first?["event"] as? String == "run.start")
        #expect(firstRunIDs.last?["event"] as? String == "run.end")
        #expect(secondRunIDs.first?["event"] as? String == "run.start")
        #expect(secondRunIDs.last?["status"] as? String == "completed")

        let onlySecond = try #require(ExecutionTrace.extractRunLines(from: file, runID: second.runID))
        #expect(!onlySecond.contains(first.runID))
        #expect(onlySecond.contains(second.runID))

        let recent = try #require(ExecutionTrace.readRecentLines(from: file, limit: 3))
        #expect(recent.split(separator: "\n").count == 3)
    }

    @Test func cancellationIsRethrownAndPrivateValuesAreAbsent() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ohmydive.jsonl")
        let trace = ExecutionTrace(fileURL: file, mode: .act)
        let secret = "private-canary\n{\"event\":\"fake\"}"
        trace.beginStep(1)
        for action: AgentAction in [
            .type(text: secret, elementId: nil, x: nil, y: nil, submit: false),
            .replace(text: secret, elementId: nil, x: nil, y: nil, submit: true),
            .runShell(command: secret),
            .openURL(URL(string: "https://example.org/private-canary")!),
            .click(elementId: nil, x: 4, y: 5, label: secret),
            .hotkey(key: secret, modifiers: []),
        ] {
            trace.decision(action, route: .structured)
            await trace.perform(action, route: .structured, classify: { _ in .unknown }) {
                .init(method: "click", hit: "AXButton \"\(secret)\"")
            }
        }
        do {
            try await trace.perform(.openApp(name: secret), route: .local, classify: { _ in .cancelled }) {
                throw CancellationError()
            }
            Issue.record("cancellation swallowed")
        } catch is CancellationError {
            trace.finish(.cancelled, reason: .cancelled)
        }
        let events = try rows(at: file)
        #expect(events.suffix(3).compactMap { $0["event"] as? String } == ["action.end", "step.end", "run.end"])
        #expect(events.last?["status"] as? String == "cancelled")
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(!contents.contains("private-canary"))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(permissions[.posixPermissions] as? Int == 0o600)
    }

    @Test func sizeRotationAndStorageBoundaries() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ohmydive.jsonl")

        let first = ExecutionTrace(fileURL: file, mode: .act, maxFileBytes: 256)
        first.beginStep(1)
        first.frame(pid: 1, app: "Safari", revision: 1, hash: 1, ageMs: 10, timedOut: false, controls: 5, axMs: 2)
        first.finish(.completed)

        // Second run triggers rotation into ohmydive.jsonl.1 once size >= 256 bytes.
        let second = ExecutionTrace(fileURL: file, mode: .act, maxFileBytes: 256)
        second.finish(.interrupted)

        let backup = file.appendingPathComponent("").deletingLastPathComponent().appendingPathComponent("ohmydive.jsonl.1")
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(FileManager.default.fileExists(atPath: file.path))
        let secondEvents = try rows(at: file)
        #expect(secondEvents.allSatisfy { $0["runID"] as? String == second.runID })

        #expect(ExecutionTrace(fileURL: nil, mode: .act).url == nil)
        let blockingFile = dir.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: blockingFile)
        #expect(ExecutionTrace(fileURL: blockingFile.appendingPathComponent("ohmydive.jsonl"), mode: .act).writeFailed)
    }
}
