import AppKit
import AVFoundation
import CoreImage
import DiveCore
import Foundation

/// End-to-end live verification of the USB iPhone full chain on a physical iPhone:
/// Xcode DDI check -> ohmydive-phone detection -> CoreMediaIO live video -> Vision OCR ->
/// real touch/swipe/text/key -> closed-loop screen change check -> clean close (no late frames).
@MainActor
enum PhoneLiveCheck {
    static func run(doActions: Bool, goal: String?) async -> Bool {
        setbuf(stdout, nil)
        NSApp.activate(ignoringOtherApps: true)
        let ddi = PhoneDeveloperImage.local()
        let initialCameraAuth = AVCaptureDevice.authorizationStatus(for: .video)
        print("PHONE_CHECK ddi=\(ddi?.path ?? "missing")")
        print("PHONE_CHECK camera_auth=\(initialCameraAuth.rawValue) (authorized=3)")

        let phone = PhoneSession()
        phone.open()
        defer { phone.close() }

        let waitSeconds: TimeInterval = (initialCameraAuth == .notDetermined) ? 120 : 40
        let deadline = Date().addingTimeInterval(waitSeconds)
        var installedDDI = false
        while Date() < deadline {
            if phone.status.canTouch { break }
            if !doActions && goal == nil && phone.status.hasPicture && phone.status.control != .connecting && phone.status.control != .closed {
                break
            }
            if case .installImage(let replace) = phone.status.card, !installedDDI {
                print("PHONE_CHECK installing DDI (replace=\(replace))...")
                installedDDI = true
                phone.installImage(replace: replace)
            }
            if phone.status.capture == .failed(.cameraDenied) || phone.status.capture == .failed(.cameraRestricted) {
                print("PHONE_CHECK BLOCKED: camera permission denied/restricted (\(phone.status.capture))")
                return false
            }
            try? await Task.sleep(for: .milliseconds(250))
        }

        print("PHONE_CHECK status=\(phone.status.line) hasPicture=\(phone.status.hasPicture) canTouch=\(phone.status.canTouch) card=\(String(describing: phone.status.card))")
        guard phone.status.hasPicture, let frame = phone.frames.latest else {
            print("PHONE_CHECK FAILED: no live iPhone video frame received")
            return false
        }

        let size = phone.frameSize ?? .zero
        print("PHONE_CHECK video_frame=\(Int(size.width))x\(Int(size.height))")

        let context = CIContext()
        do {
            let jpeg = try frame.jpeg(context)
            let ocr = try await frame.words()
            print("PHONE_CHECK jpeg_bytes=\(jpeg.count) ocr_lines=\(ocr.lines.count)")
        } catch {
            print("PHONE_CHECK FAILED: frame processing error \(error.localizedDescription)")
            return false
        }

        if doActions {
            guard phone.status.canTouch else {
                print("PHONE_CHECK FAILED: touch channel not ready (control=\(phone.status.control))")
                return false
            }
            phone.beginAgent()
            defer { phone.endAgent() }
            do {
                let beforeGrid = phone.frames.latest?.grid
                let inputs = phone.humanInputs

                // 1. Home button
                try await phone.perform(.button(.home), after: inputs)
                try? await Task.sleep(for: .milliseconds(700))

                // 2. Swipe down for Spotlight
                try await phone.perform(.swipe(fromX: 0.5, fromY: 0.35, toX: 0.5, toY: 0.62, ms: 250), after: inputs)
                try? await Task.sleep(for: .milliseconds(900))
                let afterSpotlight = phone.frames.latest
                let spotlightDelta = (beforeGrid != nil && afterSpotlight != nil)
                    ? afterSpotlight!.grid.change(since: beforeGrid!)
                    : -1
                print(String(format: "PHONE_CHECK spotlight_delta=%.4f", spotlightDelta))

                // 3. Text injection (pasteboard path) + auto-allow paste alert + Vision OCR verification
                try await phone.perform(.text("OhMyDive"), after: inputs)
                let autoAllowedPaste = try await phone.confirmPasteAlertIfShown(after: inputs)
                print("PHONE_CHECK paste_alert_auto_allowed=\(autoAllowedPaste)")
                try? await Task.sleep(for: .milliseconds(600))
                let typedOCR = try await phone.frames.latest?.words()
                if !autoAllowedPaste, let typedOCR {
                    let pasteHints = typedOCR.lines.filter { line in
                        let lower = line.text.lowercased()
                        return lower.contains("粘贴") || lower.contains("paste") || lower.contains("允许") || lower.contains("allow")
                    }.map { String(format: "%@ @(%.2f,%.2f)", $0.text, $0.center.x, $0.center.y) }
                    print("PHONE_CHECK paste_dialog_lines=\(pasteHints)")
                }
                let sawTyped = typedOCR?.lines.contains { $0.text.localizedCaseInsensitiveContains("ohmydive") } ?? false
                print("PHONE_CHECK text_inject_ocr_seen=\(sawTyped) lines=\(typedOCR?.lines.count ?? 0)")

                // 4. Backspace x8 (HID keyboard path)
                try await phone.perform(.key(usage: PhoneAction.Key.delete, times: 8), after: inputs)
                try? await Task.sleep(for: .milliseconds(500))

                // 5. Return Home cleanly
                try await phone.perform(.button(.home), after: inputs)
                try? await Task.sleep(for: .milliseconds(600))

                // 6. Human takeover revokes stale agent action
                _ = phone.fingerDown(at: CGPoint(x: 0.5, y: 0.5))
                phone.fingerUp(at: CGPoint(x: 0.5, y: 0.5))
                var revoked = false
                do {
                    try await phone.perform(.button(.home), after: inputs)
                } catch PhoneAgentError.revoked {
                    revoked = true
                }
                print("PHONE_CHECK takeover_revoked=\(revoked)")
                guard revoked else {
                    print("PHONE_CHECK FAILED: expected takeover revocation")
                    return false
                }
            } catch {
                print("PHONE_CHECK FAILED: action chain error \(error)")
                return false
            }
        }

        if let goal, !goal.isEmpty {
            let apiKey = ModelCredentials.apiKey
            guard !apiKey.isEmpty else {
                print("PHONE_CHECK FAILED: no DeepSeek API key configured for --goal")
                return false
            }
            let engine = PhoneAgentEngine(phone: phone)
            let logger = RunLogger(echoStdout: true)
            var completedMsg: String?
            var failedMsg: String?
            do {
                try await engine.run(
                    goal: goal,
                    guide: false,
                    apiKey: apiKey,
                    maxSteps: 6,
                    priorContext: nil,
                    thread: ContextThread(contextWindow: 128_000),
                    logger: logger,
                    callbacks: .init(
                        threadChanged: { _ in },
                        emit: { event in
                            switch event {
                            case .acting(let step, _, let action, let thought, _):
                                print("PHONE_AGENT step=\(step) action=\(action) thought=\(thought)")
                            case .completed(let msg):
                                completedMsg = msg
                                print("PHONE_AGENT COMPLETED: \(msg)")
                            case .failed(let msg):
                                failedMsg = msg
                                print("PHONE_AGENT FAILED: \(msg)")
                            case .suspended(let msg):
                                failedMsg = msg
                                print("PHONE_AGENT SUSPENDED: \(msg)")
                            case .interrupted(let msg):
                                failedMsg = msg
                                print("PHONE_AGENT INTERRUPTED: \(msg)")
                            default:
                                break
                            }
                        },
                        confirm: { req in
                            print("PHONE_AGENT SAFETY_CONFIRM_REQUIRED: \(req.reason) (auto-denied in live check)")
                            return false
                        },
                        waitForGuideAdvance: {},
                        advanceGuide: {}
                    )
                )
            } catch {
                print("PHONE_AGENT ERROR: \(error.localizedDescription)")
                return false
            }
            guard completedMsg != nil else {
                print("PHONE_CHECK FAILED: agent did not complete (\(failedMsg ?? "unknown"))")
                return false
            }
        }

        // Verify clean close discards any late capture frames.
        phone.close()
        try? await Task.sleep(for: .milliseconds(850))
        let clearedAfterClose = (phone.frames.latest == nil)
        print("PHONE_CHECK close_frames_cleared=\(clearedAfterClose)")
        guard clearedAfterClose else {
            print("PHONE_CHECK FAILED: late frame leaked after close()")
            return false
        }

        print("PHONE_CHECK PASS")
        return true
    }
}
