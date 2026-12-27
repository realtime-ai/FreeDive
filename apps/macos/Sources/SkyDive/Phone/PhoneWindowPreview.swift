import AppKit
import DiveCore
import SwiftUI

/// Draws the iPhone window in its states to PNG files. Needs no phone, no permission and no helper.
@MainActor
enum PhoneWindowPreview {
    private static let device = PhoneDevice(id: "preview", name: "我的 iPhone", model: "iPhone 14", osVersion: "26.1", trust: .trusted)

    static func render(to folder: String) async -> Bool {
        let folder = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func status(_ change: (inout PhoneStatus) -> Void) -> PhoneStatus {
            var status = PhoneStatus()
            status.helper = .running
            change(&status)
            return status
        }
        func live(_ control: PhoneControlState, image: Bool = true) -> PhoneStatus {
            status { $0.device = device; $0.capture = .live(width: 590, height: 1278); $0.control = control; $0.hasLocalImage = image }
        }
        let frame = drawnFrame()
        let cases: [(String, PhoneStatus, Bool, Bool, CGPoint?)] = [
            ("1-plug-in", status { _ in }, false, false, nil),
            ("2-trust", status { $0.device = PhoneDevice(id: "p", name: "我的 iPhone", model: "", osVersion: "", trust: .untrusted) }, false, false, nil),
            ("3-developer-mode", live(.unavailable(.developerModeOff)), true, false, nil),
            ("4-install-image", live(.unavailable(.imageMissing)), true, false, nil),
            ("5-ready", live(.ready), true, false, nil),
            ("6-agent", live(.ready), true, true, nil),
            ("7-guide", live(.unavailable(.developerModeOff)), true, false, CGPoint(x: 0.5, y: 0.42)),
        ]
        var written = 0
        for (name, status, hasPicture, agentIsActive, target) in cases {
            let phone = PhoneSession()
            phone.preview(status, frame: hasPicture ? frame : nil, agentIsActive: agentIsActive, target: target)
            let view = NSHostingView(rootView: PhoneWindowView(phone: phone))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 832),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(200))
            guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: image)
            guard let data = image.representation(using: .png, properties: [:]),
                  (try? data.write(to: folder.appendingPathComponent("\(name).png"))) != nil else { continue }
            written += 1
        }
        // Also render OhMyDive's main CommandPanel in Mac idle (showing direct iPhone button) and iPhone modes.
        let panelCases: [(String, ControlTarget, PhoneStatus?, CGSize)] = [
            ("0-panel-mac-idle", .mac, nil, CGSize(width: 560, height: 336)),
            ("0-panel-phone-setup", .phone, live(.unavailable(.imageMissing)), CGSize(width: 560, height: 378)),
            ("0-panel-phone-ready", .phone, live(.ready), CGSize(width: 560, height: 378)),
        ]
        var panelWritten = 0
        for (name, targetMode, phoneStatus, panelSize) in panelCases {
            let session = SkyDiveSession(overlay: ScreenOverlay(), takeover: TakeoverMonitor())
            session.permissionReminderDismissed = true
            session.target = targetMode
            if let phoneStatus {
                session.phone.preview(phoneStatus, frame: frame)
            }
            let view = NSHostingView(rootView: CommandPanel(session: session, resize: { _ in }))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: panelSize),
                styleMask: [.borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(200))
            guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: image)
            guard let data = image.representation(using: .png, properties: [:]),
                  (try? data.write(to: folder.appendingPathComponent("\(name).png"))) != nil else { continue }
            panelWritten += 1
        }
        print("PHONE_PREVIEW \(written)/\(cases.count) windows + \(panelWritten)/\(panelCases.count) panels → \(folder.path)")
        return written == cases.count && panelWritten == panelCases.count
    }

    /// The video layer is drawn by the window server only, so the pictures show the frame as black.
    private static func drawnFrame() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 590, 1278, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        return buffer
    }
}
