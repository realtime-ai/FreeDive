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
        let cases: [(String, PhoneStatus, Bool, Bool)] = [
            ("1-plug-in", status { _ in }, false, false),
            ("2-trust", status { $0.device = PhoneDevice(id: "p", name: "我的 iPhone", model: "", osVersion: "", trust: .untrusted) }, false, false),
            ("3-developer-mode", live(.unavailable(.developerModeOff)), true, false),
            ("4-install-image", live(.unavailable(.imageMissing)), true, false),
            ("5-ready", live(.ready), true, false),
            ("6-agent", live(.ready), true, true),
        ]
        var written = 0
        for (name, status, hasPicture, agentIsActive) in cases {
            let phone = PhoneSession()
            phone.preview(status, frame: hasPicture ? frame : nil, agentIsActive: agentIsActive)
            let view = NSHostingView(rootView: PhoneWindowView(phone: phone))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 820), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(200))
            guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: image)
            guard let data = image.representation(using: .png, properties: [:]),
                  (try? data.write(to: folder.appendingPathComponent("\(name).png"))) != nil else { continue }
            written += 1
        }
        print("PHONE_PREVIEW \(written)/\(cases.count) → \(folder.path)")
        return written == cases.count
    }

    /// The video layer is drawn by the window server only, so the pictures show the frame as black.
    private static func drawnFrame() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 590, 1278, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        return buffer
    }
}
