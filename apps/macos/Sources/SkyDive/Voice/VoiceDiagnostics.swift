import AppKit
import AVFoundation
import ScreenCaptureKit

/// Local diagnostic. Captures only this process's changing test card. Never calls a model.
@MainActor
enum VoiceDiagnostics {
    static func checkStream() async throws {
        let audio = AVCaptureDevice.authorizationStatus(for: .audio)
        print("Microphone authorization: \(audio.rawValue) (authorized=3). No microphone opened.")
        guard CGPreflightScreenCaptureAccess() else {
            throw AudioDiagnosticError("屏幕录制权限未就绪")
        }
        let window = NSWindow(contentRect: NSRect(x: 60, y: 100, width: 420, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "OhMyDive · 屏幕采集自检"
        window.backgroundColor = .systemBlue
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(350))
        let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let own = list.windows.first(where: {
            $0.windowID == CGWindowID(window.windowNumber) &&
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }) else { throw AudioDiagnosticError("未找到自检窗口") }

        let stream = ScreenChangeStream()
        try await stream.start(window: own)
        do {
            for i in 0..<16 {
                window.backgroundColor = i.isMultiple(of: 2) ? .systemYellow : .systemBlue
                try await Task.sleep(for: .milliseconds(180))
                try stream.requireActiveCapture()
            }
            let count = stream.currentStats.totalFrames
            guard count > 1, stream.lastCapturedFrame != nil else {
                throw AudioDiagnosticError("采集未收到有效更新")
            }
            print("PASS: own window, \(count) frames")
            // Simulate the delegate callback with a cached frame still present.
            stream.recordInterruption(NSError(domain: SCStreamErrorDomain, code: -3821), log: { print($0) })
            do {
                try stream.requireActiveCapture()
                throw AudioDiagnosticError("停流后没有阻断动作")
            } catch let error as AudioDiagnosticError { throw error }
            catch {
                guard error.localizedDescription.contains("-3821") else { throw error }
                print("PASS: simulated system stop blocks cached frame")
            }
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }
}

private struct AudioDiagnosticError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
