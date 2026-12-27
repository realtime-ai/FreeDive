// Adapted from agent-mobile (https://github.com/francize/agent-mobile), MIT License,
// Copyright (c) 2026 agent-mobile contributors. See THIRD_PARTY_NOTICES.md.

import DiveCore
import Foundation
import os

/// Runs `ohmydive-phone`, which owns the touch channel, and talks to it. One client runs one process.
final class PhoneHelperClient: @unchecked Sendable {
    /// Private serial queue, in the order the helper wrote. Set before `start`.
    var onEvent: (@Sendable (PhoneEvent) -> Void)?
    /// Exactly once, on the same queue. Set before `start`.
    var onExit: (@Sendable () -> Void)?

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostics = Pipe()
    private let writer = DispatchQueue(label: "ohmydive.phone.writer", qos: .userInteractive)
    private let events = DispatchQueue(label: "ohmydive.phone.events", qos: .userInteractive)
    private let isOpen = OSAllocatedUnfairLock(initialState: false)
    private let logger = Logger(subsystem: "OhMyDive", category: "phone-helper")

    init(executable: URL) {
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        // The key of the model is none of its business.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.uppercased().contains("API_KEY") }
    }

    func start() throws {
        // A write after the helper died must fail with EPIPE, not end the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            isOpen.withLock { $0 = false }
            // What it still wrote comes first.
            events.asyncAfter(deadline: .now() + 0.2) { self.onExit?() }
        }
        try process.run()
        isOpen.withLock { $0 = true }

        let splitter = OSAllocatedUnfairLock(initialState: PhoneLineSplitter())
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return handle.readabilityHandler = nil }
            let lines = splitter.withLock { $0.append(chunk) }
            self?.deliver(lines)
        }
        diagnostics.fileHandleForReading.readabilityHandler = { [logger] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return handle.readabilityHandler = nil }
            logger.debug("\(String(decoding: chunk, as: UTF8.self), privacy: .private)")
        }
    }

    /// Any thread, never blocks, keeps the order.
    func send(_ command: PhoneCommand) {
        isOpen.withLock { isOpen in
            guard isOpen else { return }
            writer.async { [self] in
                do {
                    try input.fileHandleForWriting.write(contentsOf: command.encoded())
                } catch {
                    self.isOpen.withLock { $0 = false }
                }
            }
        }
    }

    /// Closing its input tells the helper to lift every finger and key and to quit. It is ended after 2 s if it does not.
    func stop() {
        let wasOpen = isOpen.withLock { isOpen in
            defer { isOpen = false }
            return isOpen
        }
        guard wasOpen else { return }
        writer.async { [self] in try? input.fileHandleForWriting.close() }
        events.asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { process.terminate() }
        }
    }

    private func deliver(_ lines: [Data]) {
        events.async { [self] in
            for line in lines {
                guard let event = PhoneEvent(line: line) else {
                    logger.error("unreadable event")
                    continue
                }
                onEvent?(event)
            }
        }
    }

    // MARK: Where it is

    static let name = "ohmydive-phone"

    /// In the app it is next to the other helpers. In development it is where cargo puts it.
    static func locate() -> URL? {
        let files = FileManager.default
        if let path = ProcessInfo.processInfo.environment["OHMYDIVE_PHONE_HELPER"], !path.isEmpty {
            return files.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        if files.isExecutableFile(atPath: bundled.path) { return bundled }

        guard var folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else { return nil }
        for _ in 0..<6 {
            for build in ["release", "debug"] {
                let candidate = folder.appendingPathComponent("PhoneHelper/target/\(build)/\(name)")
                if files.isExecutableFile(atPath: candidate.path) { return candidate }
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}
