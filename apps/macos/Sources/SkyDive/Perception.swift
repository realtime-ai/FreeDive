import LiveHarness
import AppKit
import CoreImage
import ScreenCaptureKit
import DiveCore

func monotonicMs() -> Double {
    ProcessInfo.processInfo.systemUptime * 1000
}

enum CaptureScope: Equatable, Hashable, Sendable {
    case auto
    case display(CGDirectDisplayID)
    case window(CGWindowID)

    var lockedWindowID: CGWindowID? {
        if case .window(let id) = self { return id }
        return nil
    }

    var lockedDisplayID: CGDirectDisplayID? {
        if case .display(let id) = self { return id }
        return nil
    }
}

struct DisplayDescriptor: Identifiable, Hashable, Sendable {
    let id: CGDirectDisplayID
    let index: Int
    let isPrimary: Bool
    let spatialLabel: String
    let frame: CGRect

    var displayLabel: String {
        "屏幕 \(index) · \(spatialLabel) (\(Int(frame.width))×\(Int(frame.height)))"
    }
}

struct WindowDescriptor: Identifiable, Hashable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    let frame: CGRect
    let displayIndex: Int
    let displayID: CGDirectDisplayID

    init(id: CGWindowID, pid: pid_t, appName: String, title: String, frame: CGRect,
         displayIndex: Int = 1, displayID: CGDirectDisplayID = 0) {
        self.id = id
        self.pid = pid
        self.appName = appName
        self.title = title
        self.frame = frame
        self.displayIndex = displayIndex
        self.displayID = displayID
    }

    var displayLabel: String {
        let base: String
        if title.isEmpty {
            base = appName
        } else {
            let short = title.count > 24 ? String(title.prefix(24)) + "…" : title
            base = "\(appName) · \(short)"
        }
        return "[屏\(displayIndex)] \(base)"
    }
}

struct ResolvedElement {
    let model: WindowElement
    let screenRect: CGRect
    let axElement: AXUIElement
    /// Page content (descendant of `AXWebArea`) rather than browser chrome.
    var inWeb = false
}

struct AccessibilitySnapshot {
    let windowRect: CGRect
    let elements: [ResolvedElement]
    let focusedField: String?
    let activeURL: String?

    init(windowRect: CGRect, elements: [ResolvedElement], focusedField: String? = nil, activeURL: String? = nil) {
        self.windowRect = windowRect
        self.elements = elements
        self.focusedField = focusedField
        self.activeURL = activeURL
    }

    func element(id: Int?) -> ResolvedElement? {
        guard let id else { return nil }
        return elements.first { $0.model.id == id }
    }

    var visibleTextSummary: String {
        elements.prefix(18).compactMap { item in
            let title = item.model.title
            let value = item.model.value
            if !title.isEmpty && !value.isEmpty { return "\(title):\(value)" }
            if !title.isEmpty { return title }
            if !value.isEmpty { return value }
            return nil
        }.joined(separator: " | ")
    }
}

struct CapturedFrame: @unchecked Sendable {
    let image: CGImage
    let revision: Int
    let metrics: ChangeMetrics
    let receivedMs: Double
    let stats: CaptureStats

    func encodeJPEG(context: CIContext, maxWidth: CGFloat = 960, quality: CGFloat = 0.60) throws -> Data {
        try Self.encodeJPEG(image: image, context: context, maxWidth: maxWidth, quality: quality)
    }

    static func encodeJPEG(image: CGImage, context: CIContext, maxWidth: CGFloat = 960, quality: CGFloat = 0.60) throws -> Data {
        var ci = CIImage(cgImage: image)
        let width = ci.extent.width
        if width > maxWidth, width > 0 {
            let scale = maxWidth / width
            ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(
                of: ci,
                colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
              ) else {
            throw Failure("画面 JPEG 编码失败")
        }
        return data
    }

    /// Crops `image` to `targetRect` (in Quartz screen coordinates inside `displayRect`) and returns
    /// the pixel-cropped `CGImage` together with its exact pixel-aligned Quartz `CGRect`.
    func cropped(to targetRect: CGRect, displayRect: CGRect) -> (image: CGImage, rect: CGRect) {
        guard displayRect.width > 1, displayRect.height > 1,
              image.width > 1, image.height > 1,
              targetRect != displayRect else {
            return (image, displayRect)
        }
        let sx = CGFloat(image.width) / displayRect.width
        let sy = CGFloat(image.height) / displayRect.height
        let fullPx = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pxRect = CGRect(
            x: ((targetRect.minX - displayRect.minX) * sx).rounded(.down),
            y: ((targetRect.minY - displayRect.minY) * sy).rounded(.down),
            width: (targetRect.width * sx).rounded(.up),
            height: (targetRect.height * sy).rounded(.up)
        ).intersection(fullPx)
        guard pxRect.width >= 64, pxRect.height >= 64,
              let sub = image.cropping(to: pxRect) else {
            return (image, displayRect)
        }
        let exactRect = CGRect(
            x: displayRect.minX + pxRect.minX / sx,
            y: displayRect.minY + pxRect.minY / sy,
            width: pxRect.width / sx,
            height: pxRect.height / sy
        )
        return (sub, exactRect)
    }
}

struct CaptureStreamInterrupted: LocalizedError, Sendable {
    let domain: String
    let code: Int
    let underlyingDescription: String
    let message: String

    var errorDescription: String? { message }

    init(error: Error) {
        let ns = error as NSError
        self.domain = ns.domain
        self.code = ns.code
        self.underlyingDescription = ns.localizedDescription
        let detail: String
        switch (ns.domain, ns.code) {
        case (SCStreamErrorDomain, -3821): detail = "系统已停止屏幕采集。"
        case (SCStreamErrorDomain, -3817): detail = "屏幕采集已由用户停止。"
        default: detail = ns.localizedDescription
        }
        self.message = "画面采集已中断：\(detail) [\(ns.domain) \(ns.code)]"
    }

    init(reason: String) {
        self.domain = "local.skydive.capture"
        self.code = -1
        self.underlyingDescription = reason
        self.message = "画面采集已中断：\(reason)"
    }
}

/// Captures a target window (or full display excluding SkyDive) at 8 FPS via ScreenCaptureKit,
/// gating frames with `ChangeGate` so only meaningful visual changes are emitted to the model.
/// Immediately materializes owned `CGImage` snapshots so `SCStream`'s `CVPixelBuffer` pool never stalls.
final class ScreenChangeStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let targetFPS: Int = 8

    private let queue = DispatchQueue(label: "local.skydive.capture8fps", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var gate: ChangeGate
    private var revision = 0
    private var stats = CaptureStats(fps: ScreenChangeStream.targetFPS)
    private var latestFrame: CapturedFrame?
    private var mostRecentFrame: CapturedFrame?
    private var lastSampleMs: Double = 0
    private var needsFreshLiveFrame = false
    private var streamError: Error?
    private var onStats: (@Sendable (CaptureStats) -> Void)?

    var currentRevision: Int { queue.sync { revision } }
    var currentStats: CaptureStats { queue.sync { stats } }
    /// Latest frame that passed the significant-change gate.
    var lastCapturedFrame: CapturedFrame? { queue.sync { latestFrame } }
    /// Freshest live 4 FPS frame regardless of threshold (used as non-stale fallback after small UI changes).
    var latestLiveFrame: CapturedFrame? { queue.sync { mostRecentFrame ?? latestFrame } }
    var lastError: Error? { queue.sync { streamError } }
    var lastSampleReceivedMs: Double { queue.sync { lastSampleMs } }

    /// A buffered image may still exist after ScreenCaptureKit revokes the stream.
    /// Check at the input boundary as well as before consuming a frame.
    func requireActiveCapture() throws {
        try Task.checkCancellation()
        if let error = lastError {
            throw CaptureStreamInterrupted(error: error)
        }
    }

    init(pixelDeltaThreshold: Int = 28, changedRatioThreshold: Double = 0.025,
         onStats: (@Sendable (CaptureStats) -> Void)? = nil) {
        self.gate = ChangeGate(pixelDeltaThreshold: pixelDeltaThreshold, changedRatioThreshold: changedRatioThreshold)
        self.onStats = onStats
        super.init()
    }

    func start(window: SCWindow) async throws {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(window.frame.width))
        config.height = max(1, Int(window.frame.height))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.targetFPS))
        config.queueDepth = 6
        config.showsCursor = true
        config.ignoreShadowsSingleWindow = true

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let sc = SCStream(filter: filter, configuration: config, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = sc
        try await sc.startCapture()
    }

    func start(display: SCDisplay, excludingApp: SCRunningApplication?, testWindow: SCWindow? = nil) async throws {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(display.width))
        config.height = max(1, Int(display.height))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.targetFPS))
        config.queueDepth = 6
        config.showsCursor = true

        let excludedApps = excludingApp.map { [$0] } ?? []
        let filter = testWindow.map { SCContentFilter(display: display, including: [$0]) }
            ?? SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let sc = SCStream(filter: filter, configuration: config, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = sc
        try await sc.startCapture()
    }

    func stop() async {
        let active = stream
        stream = nil
        if let active {
            try? await active.stopCapture()
        }
    }

    func forceNextFrame() {
        queue.sync {
            gate.reset()
            needsFreshLiveFrame = true
        }
    }

    /// Forces the very next 4 FPS sample to detach a fresh CGImage even if pixel change is tiny (< 0.3%),
    /// preventing post-action steps from reading a stale pre-action screenshot.
    func requestFreshLiveFrame() {
        queue.sync { needsFreshLiveFrame = true }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        recordInterruption(error)
    }

    func recordInterruption(_ error: Error, log: @escaping @Sendable (String) -> Void = { RunLogger.appendLine($0) }) {
        queue.async { [weak self] in
            guard let self, self.streamError == nil else { return }
            self.streamError = error
            let ns = error as NSError
            let age = self.mostRecentFrame.map { Int(monotonicMs() - $0.receivedMs) } ?? -1
            let disk = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
            let free = (disk?[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
            log("CAPTURE_STOP domain=\(ns.domain) code=\(ns.code) frames=\(self.stats.totalFrames) lastFrameAgeMs=\(age) diskFreeBytes=\(free)")
        }
    }

    private func detachCGImage(from buffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: buffer)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let ts = monotonicMs()
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else {
            return
        }

        let samples = Self.downsampleRGB(buffer: buffer)
        let metrics = gate.evaluate(samples)

        lastSampleMs = ts
        stats.totalFrames += 1
        stats.lastChangeRatio = metrics.ratio

        if metrics.changed {
            guard let cg = detachCGImage(from: buffer) else { return }
            revision += 1
            stats.significantFrames += 1
            let frame = CapturedFrame(image: cg, revision: revision, metrics: metrics, receivedMs: ts, stats: stats)
            latestFrame = frame
            mostRecentFrame = frame
            needsFreshLiveFrame = false
        } else {
            stats.skippedFrames += 1
            // Only detach a GPU CGImage on skipped frames when subtle pixel motion occurred
            // (ratio >= 0.003), before the first frame, or when a post-action fresh frame was requested.
            if mostRecentFrame == nil || needsFreshLiveFrame || metrics.ratio >= 0.003 {
                if let cg = detachCGImage(from: buffer) {
                    let live = CapturedFrame(image: cg, revision: revision, metrics: metrics, receivedMs: ts, stats: stats)
                    mostRecentFrame = live
                    needsFreshLiveFrame = false
                    if latestFrame == nil {
                        latestFrame = live
                    }
                }
            }
        }
        if let onStats, (metrics.changed || stats.totalFrames % 4 == 0) {
            onStats(stats)
        }
    }

    /// Samples an ~80x45 RGB grid from a 32BGRA CVPixelBuffer in < 0.3 ms.
    private static func downsampleRGB(buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            return []
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0 else { return [] }

        let stepX = max(4, width / 80)
        let stepY = max(4, height / 45)
        var samples = [UInt8]()
        samples.reserveCapacity(((width / stepX) + 1) * ((height / stepY) + 1) * 3)

        var y = stepY / 2
        while y < height {
            let row = base + y * bytesPerRow
            var x = stepX / 2
            while x < width {
                let offset = x * 4
                samples.append(row[offset])     // B
                samples.append(row[offset + 1]) // G
                samples.append(row[offset + 2]) // R
                x += stepX
            }
            y += stepY
        }
        return samples
    }

    /// Downsamples a CGImage with the exact same 80x45 BGRA sampling grid as `downsampleRGB(buffer:)`
    /// so `ChangeGate` can compare read-only `SCScreenshotManager` pre-plan frames against live stream frames.
    static func downsampleRGB(cgImage: CGImage) -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return [] }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drawn = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }

        let stepX = max(4, width / 80)
        let stepY = max(4, height / 45)
        var samples = [UInt8]()
        samples.reserveCapacity(((width / stepX) + 1) * ((height / stepY) + 1) * 3)
        var y = stepY / 2
        while y < height {
            let rowStart = y * bytesPerRow
            var x = stepX / 2
            while x < width {
                let offset = rowStart + x * 4
                samples.append(buffer[offset])     // B
                samples.append(buffer[offset + 1]) // G
                samples.append(buffer[offset + 2]) // R
                x += stepX
            }
            y += stepY
        }
        return samples
    }
}

enum WindowLocator {
    private static let ignoredApps: Set<String> = ["Window Server", "Dock", "Control Center", "Notification Center"]

    private static let goalAppAliases: [(keywords: [String], appNames: [String])] = [
        (["企业微信", "企微", "wecom", "wxwork"], ["企业微信", "wecom", "wxwork"]),
        (["微信", "wechat"], ["微信", "wechat"]),
        (["chrome", "谷歌浏览器", "x.com", "twitter", "发帖", "推文"], ["google chrome", "chrome"]),
        (["safari"], ["safari"]),
        (["终端", "terminal", "iterm"], ["terminal", "终端", "iterm2", "warp", "ghostty"]),
        (["访达", "finder"], ["finder", "访达"]),
        (["备忘录", "notes"], ["notes", "备忘录"]),
        (["飞书", "feishu", "lark"], ["飞书", "feishu", "lark"]),
        (["slack"], ["slack"]),
        (["vscode", "vs code", "cursor"], ["visual studio code", "code", "cursor"])
    ]

    private static func buildDisplayInfos(from content: SCShareableContent, myPID: pid_t) -> ([DisplayInfo], [CGDirectDisplayID: SCDisplay]) {
        let mainDisplayID = CGMainDisplayID()
        let byID = Dictionary(uniqueKeysWithValues: content.displays.map { ($0.displayID, $0) })
        let baseInfos: [DisplayInfo] = content.displays.map { d in
            DisplayInfo(
                id: d.displayID,
                index: 0,
                isPrimary: d.displayID == mainDisplayID,
                frame: CropBox(x: d.frame.minX, y: d.frame.minY, width: d.frame.width, height: d.frame.height)
            )
        }
        let normalized = DisplayLayout.normalize(baseInfos)

        var windowsPerDisplay: [UInt32: [String]] = [:]
        for win in content.windows {
            guard let owner = win.owningApplication,
                  owner.processID != myPID,
                  win.windowLayer == 0,
                  win.frame.width >= 200, win.frame.height >= 140 else { continue }
            let appName = owner.applicationName.isEmpty ? owner.bundleIdentifier : owner.applicationName
            guard !ignoredApps.contains(appName) else { continue }
            let wBox = CropBox(x: win.frame.minX, y: win.frame.minY, width: win.frame.width, height: win.frame.height)
            guard let ownerDisplay = DisplayLayout.displayContaining(window: wBox, in: normalized) else { continue }
            let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = title.isEmpty ? appName : "\(appName)「\(title.prefix(24))」"
            var list = windowsPerDisplay[ownerDisplay.id] ?? []
            if !list.contains(summary) && list.count < 4 {
                list.append(summary)
                windowsPerDisplay[ownerDisplay.id] = list
            }
        }

        let enriched = normalized.map { d in
            DisplayInfo(
                id: d.id,
                index: d.index,
                isPrimary: d.isPrimary,
                frame: d.frame,
                spatialLabel: d.spatialLabel,
                topWindows: windowsPerDisplay[d.id] ?? []
            )
        }
        return (enriched, byID)
    }

    static func listDisplaysAndWindows() async throws -> (displays: [DisplayDescriptor], windows: [WindowDescriptor]) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let (infos, _) = buildDisplayInfos(from: content, myPID: myPID)
        let displays = infos.map { info in
            DisplayDescriptor(
                id: info.id,
                index: info.index,
                isPrimary: info.isPrimary,
                spatialLabel: info.spatialLabel,
                frame: CGRect(x: info.frame.x, y: info.frame.y, width: info.frame.width, height: info.frame.height)
            )
        }

        let windows: [WindowDescriptor] = content.windows.compactMap { win in
            guard let owner = win.owningApplication,
                  owner.processID != myPID,
                  win.windowLayer == 0,
                  win.frame.width >= 200, win.frame.height >= 140 else {
                return nil
            }
            let appName = owner.applicationName.isEmpty ? owner.bundleIdentifier : owner.applicationName
            guard !ignoredApps.contains(appName) else { return nil }
            let wBox = CropBox(x: win.frame.minX, y: win.frame.minY, width: win.frame.width, height: win.frame.height)
            let ownerDisp = DisplayLayout.displayContaining(window: wBox, in: infos)
            return WindowDescriptor(
                id: win.windowID,
                pid: owner.processID,
                appName: appName,
                title: win.title ?? "",
                frame: win.frame,
                displayIndex: ownerDisp?.index ?? 1,
                displayID: ownerDisp?.id ?? 0
            )
        }
        return (displays, windows)
    }

    static func shareableWindows() async throws -> [WindowDescriptor] {
        try await listDisplaysAndWindows().windows
    }

    /// Builds a compact multi-display text overview for the model prompt (empty on single-display Macs).
    static func displayInventory(currentDisplayID: CGDirectDisplayID) async -> (text: String, infos: [DisplayInfo]) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return ("", [])
        }
        let (infos, _) = buildDisplayInfos(from: content, myPID: myPID)
        return (DisplayLayout.formatInventory(displays: infos, currentDisplayID: currentDisplayID), infos)
    }

    static func resolveDisplay(byIndex index: Int) async throws -> (display: SCDisplay, info: DisplayInfo, selfApp: SCRunningApplication?) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let selfApp = content.applications.first { $0.processID == myPID }
        let (infos, byID) = buildDisplayInfos(from: content, myPID: myPID)
        guard let info = infos.first(where: { $0.index == index }),
              let scDisplay = byID[info.id] else {
            throw Failure("未找到屏幕 \(index)（当前共连接 \(infos.count) 块显示器）")
        }
        return (scDisplay, info, selfApp)
    }

    static func resolveDisplay(containing rect: CGRect) async throws -> (display: SCDisplay, info: DisplayInfo, selfApp: SCRunningApplication?)? {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let selfApp = content.applications.first { $0.processID == myPID }
        let (infos, byID) = buildDisplayInfos(from: content, myPID: myPID)
        let box = CropBox(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        guard let info = DisplayLayout.displayContaining(window: box, in: infos),
              let scDisplay = byID[info.id] else { return nil }
        return (scDisplay, info, selfApp)
    }

    static func resolveCaptureTarget(preferredWindowID: CGWindowID?, lastExternalPID: pid_t?) async throws -> (window: SCWindow?, display: SCDisplay, descriptor: WindowDescriptor, selfApp: SCRunningApplication?) {
        let scope: CaptureScope = preferredWindowID.map { .window($0) } ?? .auto
        return try await resolveCaptureTarget(scope: scope, lastExternalPID: lastExternalPID, goal: nil)
    }

    static func resolveCaptureTarget(
        scope: CaptureScope,
        lastExternalPID: pid_t?,
        goal: String? = nil
    ) async throws -> (window: SCWindow?, display: SCDisplay, descriptor: WindowDescriptor, selfApp: SCRunningApplication?) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let selfApp = content.applications.first { $0.processID == myPID }
        let (infos, byID) = buildDisplayInfos(from: content, myPID: myPID)
        guard let primaryInfo = infos.first, let primaryDisplay = byID[primaryInfo.id] ?? content.displays.first else {
            throw Failure("未检测到可用的显示器")
        }

        let candidates = content.windows.filter { win in
            guard let owner = win.owningApplication,
                  owner.processID != myPID,
                  win.windowLayer == 0,
                  win.frame.width >= 200, win.frame.height >= 140 else {
                return false
            }
            let appName = owner.applicationName.isEmpty ? owner.bundleIdentifier : owner.applicationName
            return !ignoredApps.contains(appName)
        }

        func displayInfoFor(window: SCWindow) -> DisplayInfo {
            let box = CropBox(x: window.frame.minX, y: window.frame.minY, width: window.frame.width, height: window.frame.height)
            return DisplayLayout.displayContaining(window: box, in: infos) ?? primaryInfo
        }

        func bestWindowForPID(_ pid: pid_t) -> SCWindow? {
            let appWins = candidates.filter { $0.owningApplication?.processID == pid }
            guard appWins.count > 1 else { return appWins.first }
            // Match the app's actual AXFocusedWindow so multi-monitor apps (e.g. Chrome on 2 screens) pick the focused one.
            if AXIsProcessTrusted() {
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(axApp, 0.10)
                if let focusedRef = AccessibilityReader.readAttribute(axApp, kAXFocusedWindowAttribute),
                   CFGetTypeID(focusedRef) == AXUIElementGetTypeID(),
                   let fRect = AccessibilityReader.elementFrame(focusedRef as! AXUIElement) {
                    if let exact = appWins.min(by: { a, b in
                        hypot(a.frame.midX - fRect.midX, a.frame.midY - fRect.midY) <
                        hypot(b.frame.midX - fRect.midX, b.frame.midY - fRect.midY)
                    }) {
                        return exact
                    }
                }
            }
            return appWins.first
        }

        switch scope {
        case .window(let preferredWindowID):
            guard let chosen = candidates.first(where: { $0.windowID == preferredWindowID }),
                  let owner = chosen.owningApplication else {
                throw Failure("锁定窗口已不可用，请重新选择窗口。")
            }
            let dInfo = displayInfoFor(window: chosen)
            let matchedDisplay = byID[dInfo.id] ?? primaryDisplay
            let desc = WindowDescriptor(
                id: chosen.windowID, pid: owner.processID, appName: owner.applicationName,
                title: chosen.title ?? "", frame: chosen.frame,
                displayIndex: dInfo.index, displayID: dInfo.id
            )
            return (chosen, matchedDisplay, desc, selfApp)

        case .display(let targetDisplayID):
            guard let matchedDisplay = byID[targetDisplayID],
                  let dInfo = infos.first(where: { $0.id == targetDisplayID }) else {
                throw Failure("锁定的显示器已断开连接，请重新选择目标屏幕。")
            }
            let onDisplay = candidates.first { displayInfoFor(window: $0).id == targetDisplayID }
            if let chosen = onDisplay, let owner = chosen.owningApplication {
                let desc = WindowDescriptor(
                    id: chosen.windowID, pid: owner.processID, appName: owner.applicationName,
                    title: chosen.title ?? "", frame: chosen.frame,
                    displayIndex: dInfo.index, displayID: dInfo.id
                )
                return (chosen, matchedDisplay, desc, selfApp)
            }
            let fullDesc = WindowDescriptor(
                id: 0, pid: lastExternalPID ?? 0, appName: "桌面", title: "屏幕 \(dInfo.index)",
                frame: matchedDisplay.frame, displayIndex: dInfo.index, displayID: dInfo.id
            )
            return (nil, matchedDisplay, fullDesc, selfApp)

        case .auto:
            // 1. Goal-aware routing: if the user's goal names an app already open on one of the displays,
            //    start directly on that app's display instead of wasting Step 1 switching screens.
            var goalWindow: SCWindow?
            if let goal, !goal.isEmpty {
                let lowered = goal.lowercased()
                for entry in goalAppAliases where entry.keywords.contains(where: { lowered.contains($0) }) {
                    if let hit = candidates.first(where: { win in
                        let name = (win.owningApplication?.applicationName ?? "").lowercased()
                        return entry.appNames.contains(where: { name.contains($0) })
                    }) {
                        goalWindow = hit
                        break
                    }
                }
            }

            let chosen: SCWindow? = goalWindow
                ?? (lastExternalPID.flatMap { bestWindowForPID($0) })
                ?? candidates.first

            let matchedInfo: DisplayInfo = {
                if let chosen { return displayInfoFor(window: chosen) }
                if let pt = CGEvent(source: nil)?.location {
                    let ptBox = CropBox(x: pt.x, y: pt.y, width: 1, height: 1)
                    if let hit = DisplayLayout.displayContaining(window: ptBox, in: infos) { return hit }
                }
                return primaryInfo
            }()
            let matchedDisplay = byID[matchedInfo.id] ?? primaryDisplay

            if let chosen, let owner = chosen.owningApplication {
                let desc = WindowDescriptor(
                    id: chosen.windowID, pid: owner.processID, appName: owner.applicationName,
                    title: chosen.title ?? "", frame: chosen.frame,
                    displayIndex: matchedInfo.index, displayID: matchedInfo.id
                )
                return (chosen, matchedDisplay, desc, selfApp)
            }

            let fullDesc = WindowDescriptor(
                id: 0, pid: lastExternalPID ?? 0, appName: "桌面", title: "屏幕 \(matchedInfo.index)",
                frame: matchedDisplay.frame, displayIndex: matchedInfo.index, displayID: matchedInfo.id
            )
            return (nil, matchedDisplay, fullDesc, selfApp)
        }
    }
}

enum AccessibilityReader {
    static let editableRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, "AXSearchField", kAXComboBoxRole as String
    ]

    private static let interactiveRoles: Set<String> = [
        kAXButtonRole as String,
        "AXLink",
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        "AXSearchField",
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXMenuButtonRole as String,
        kAXMenuItemRole as String,
        "AXTab",
        kAXComboBoxRole as String,
        kAXDisclosureTriangleRole as String,
        kAXSliderRole as String,
        "AXHeading"
    ]

    private static let leafRoles: Set<String> = [
        kAXStaticTextRole as String,
        kAXImageRole as String,
        kAXButtonRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXSliderRole as String,
        kAXMenuItemRole as String,
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        "AXSearchField",
        "AXProgressIndicator",
        "AXValueIndicator",
        "AXSplitter"
    ]

    static func readAttribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    /// Batches multiple AX attribute reads into a single Mach IPC round-trip.
    static func readAttributes(_ element: AXUIElement, _ keys: [String]) -> [String: CFTypeRef] {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &values)
        guard err == .success, let arr = values as? [CFTypeRef], arr.count == keys.count else {
            return [:]
        }
        var out: [String: CFTypeRef] = [:]
        out.reserveCapacity(keys.count)
        let axValueType = AXValueGetTypeID()
        for (i, key) in keys.enumerated() {
            let item = arr[i]
            if CFGetTypeID(item) == axValueType, AXValueGetType(item as! AXValue) == .axError {
                continue
            }
            out[key] = item
        }
        return out
    }

    static func rectFromAttributes(_ attrs: [String: CFTypeRef]) -> CGRect? {
        guard let posRef = attrs[kAXPositionAttribute as String],
              let sizeRef = attrs[kAXSizeAttribute as String],
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var rect = CGRect.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &rect.origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &rect.size) else {
            return nil
        }
        return rect
    }

    static func elementFrame(_ element: AXUIElement) -> CGRect? {
        rectFromAttributes(readAttributes(element, [kAXPositionAttribute as String, kAXSizeAttribute as String]))
    }

    // Run AX IPC on the generic executor so the main actor can receive voice stops.
    /// `query` (goal / plan / hint) moves controls the task names to the front of the list.
    static func readForDecision(pid: pid_t, fallbackRect: CGRect, query: String = "", budgetMs: Double = 260) async throws -> AccessibilitySnapshot {
        try Task.checkCancellation()
        let result = snapshot(pid: pid, fallbackRect: fallbackRect, query: query, budgetMs: budgetMs)
        try Task.checkCancellation()
        return result
    }

    /// `maxElements == nil` keeps every on-screen control; only the time budget bounds the crawl.
    static func snapshot(pid: pid_t, fallbackRect: CGRect, maxElements: Int? = nil, query: String = "", budgetMs: Double = 260) -> AccessibilitySnapshot {
        guard AXIsProcessTrusted(), pid > 0 else {
            return AccessibilitySnapshot(windowRect: fallbackRect, elements: [])
        }
        let deadline = monotonicMs() + max(30, budgetMs)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        let appAttrs = readAttributes(app, [
            kAXFocusedWindowAttribute as String,
            kAXMainWindowAttribute as String,
            kAXFocusedUIElementAttribute as String
        ])

        let focusedWin: AXUIElement? = appAttrs[kAXFocusedWindowAttribute as String].flatMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
        let mainWin: AXUIElement? = appAttrs[kAXMainWindowAttribute as String].flatMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
        let focusedElement: AXUIElement? = appAttrs[kAXFocusedUIElementAttribute as String].flatMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }

        let primaryWin: AXUIElement? = focusedWin ?? mainWin ?? (readAttribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first
        guard let win = primaryWin else {
            return AccessibilitySnapshot(windowRect: fallbackRect, elements: [])
        }

        let winRect = elementFrame(win) ?? fallbackRect
        // Normalize coordinates against the exact captured image frame (fallbackRect when valid)
        // so AX 0...1000 coordinates match the screenshot sent to DeepSeek 1:1.
        let referenceRect = (fallbackRect.width > 1 && fallbackRect.height > 1) ? fallbackRect : winRect
        guard referenceRect.width > 1, referenceRect.height > 1 else {
            return AccessibilitySnapshot(windowRect: fallbackRect, elements: [])
        }

        typealias Candidate = (role: String, title: String, value: String, enabled: Bool, box: CGRect, element: AXUIElement, isFocused: Bool, inWeb: Bool)
        var candidates: [Candidate] = []
        // Browser tab-strip entries are kept aside so dozens of open tabs cannot exhaust the crawl budget
        // before page content is reached; they are restored only when the window has no web content.
        var browserTabs: [Candidate] = []
        var sawWebArea = false
        var focusedFieldDesc: String?
        var activeURL: String?

        let detailKeys = [
            kAXSubroleAttribute as String,
            kAXTitleAttribute as String,
            kAXDescriptionAttribute as String,
            kAXHelpAttribute as String,
            kAXValueAttribute as String,
            kAXEnabledAttribute as String
        ]

        func extractCandidate(node: AXUIElement, role: String, box: CGRect, isFocused: Bool, inWeb: Bool = false) -> Candidate? {
            let details = readAttributes(node, detailKeys)
            if role == kAXTextFieldRole as String,
               (details[kAXSubroleAttribute as String] as? String) == "AXSecureTextField" {
                return nil
            }
            let rawTitle = (details[kAXTitleAttribute as String] as? String)
                ?? (details[kAXDescriptionAttribute as String] as? String)
                ?? (details[kAXHelpAttribute as String] as? String)
                ?? ""
            let rawValue = (details[kAXValueAttribute as String] as? String) ?? ""
            let title = cleanText(rawTitle, limit: 48)
            let value = cleanText(rawValue, limit: 48)
            let enabled = (details[kAXEnabledAttribute as String] as? Bool) ?? true

            if activeURL == nil, editableRoles.contains(role),
               (rawValue.hasPrefix("http://") || rawValue.hasPrefix("https://") ||
                (title.localizedCaseInsensitiveContains("address") && rawValue.contains("."))) {
                activeURL = cleanText(rawValue, limit: 160)
            }

            guard !title.isEmpty || !value.isEmpty || editableRoles.contains(role) else { return nil }
            return (role, title, value, enabled, box, node, isFocused, inWeb)
        }

        // Capture focused UI element first (< 2 ms) so active inputs/composers are never missed.
        if let focusedElement {
            let fAttrs = readAttributes(focusedElement, [
                kAXRoleAttribute as String,
                kAXPositionAttribute as String,
                kAXSizeAttribute as String
            ])
            let fRole = fAttrs[kAXRoleAttribute as String] as? String ?? ""
            if interactiveRoles.contains(fRole), let fBox = rectFromAttributes(fAttrs),
               fBox.width >= 6, fBox.height >= 6, referenceRect.contains(CGPoint(x: fBox.midX, y: fBox.midY)),
               let cand = extractCandidate(node: focusedElement, role: fRole, box: fBox, isFocused: true) {
                candidates.append(cand)
                var desc = "\(cand.role)"
                if !cand.title.isEmpty { desc += " \"\(cand.title)\"" }
                if !cand.value.isEmpty { desc += " =\(cand.value)" }
                focusedFieldDesc = desc
            }
        }

        let probeKeys = [
            kAXRoleAttribute as String,
            kAXPositionAttribute as String,
            kAXSizeAttribute as String,
            kAXVisibleChildrenAttribute as String
        ]

        func crawl(root: AXUIElement) {
            let crawlStartMs = monotonicMs()
            var lastCandidateFoundMs = crawlStartMs
            var priorityQueue: [(AXUIElement, Int, Bool)] = []
            var priorityCursor = 0
            var queue: [(AXUIElement, Int, Bool)] = [(root, 0, false)]
            var cursor = 0
            let maxDepth = 28
            let maxCandidates = maxElements.map { $0 * 2 } ?? .max

            while (priorityCursor < priorityQueue.count || cursor < queue.count) && candidates.count < maxCandidates {
                let now = monotonicMs()
                if Task.isCancelled || now >= deadline { break }
                // Early stall exit: if we've spent >= 140ms and found zero new controls in the last 70ms,
                // stop spinning on slow invisible subtrees (e.g. Qt/Electron containers in WeCom).
                if (now - crawlStartMs) >= 140 && (now - lastCandidateFoundMs) >= 70 { break }
                let (node, depth, inWeb): (AXUIElement, Int, Bool)
                if priorityCursor < priorityQueue.count {
                    (node, depth, inWeb) = priorityQueue[priorityCursor]
                    priorityCursor += 1
                } else {
                    (node, depth, inWeb) = queue[cursor]
                    cursor += 1
                }

                let attrs = readAttributes(node, probeKeys)
                let role = attrs[kAXRoleAttribute as String] as? String ?? ""
                let box = rectFromAttributes(attrs)

                // Cull zero-size or completely offscreen subtrees (except root window).
                if depth > 0, let box {
                    if box.width < 2 || box.height < 2 || !referenceRect.intersects(box) {
                        continue
                    }
                }

                if depth > 0, interactiveRoles.contains(role), let box,
                   box.width >= 6, box.height >= 6, referenceRect.contains(CGPoint(x: box.midX, y: box.midY)) {
                    let isDupFocused = focusedElement.map { CFEqual($0, node) } ?? false
                    if !isDupFocused, let cand = extractCandidate(node: node, role: role, box: box, isFocused: false, inWeb: inWeb) {
                        let item = ControlRanking.Item(role: cand.role, title: cand.title, inWeb: cand.inWeb)
                        if ControlRanking.isBrowserTab(item) {
                            browserTabs.append(cand)
                        } else {
                            candidates.append(cand)
                        }
                        lastCandidateFoundMs = monotonicMs()
                    }
                }

                if depth < maxDepth && !leafRoles.contains(role) {
                    // Prioritize AXWebArea content over dozens of Chrome tabs/bookmarks so page buttons
                    // (e.g. X.com Post / composer) are always discovered within the 220ms budget.
                    let isWebContent = (role == "AXWebArea")
                    if isWebContent { sawWebArea = true }
                    let childInWeb = inWeb || isWebContent
                    if let visibleKids = attrs[kAXVisibleChildrenAttribute as String] as? [AXUIElement], !visibleKids.isEmpty {
                        for child in visibleKids {
                            if isWebContent { priorityQueue.append((child, depth + 1, childInWeb)) }
                            else { queue.append((child, depth + 1, childInWeb)) }
                        }
                    } else if let kids = readAttribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                        for child in kids {
                            if isWebContent { priorityQueue.append((child, depth + 1, childInWeb)) }
                            else { queue.append((child, depth + 1, childInWeb)) }
                        }
                    }
                }
            }
        }

        // Prioritize any active modal sheets or popovers attached to the window (Save panels, Reminders date popovers)
        // so dialog buttons/inputs are never starved behind background document trees.
        if let sheets = readAttribute(win, "AXSheets") as? [AXUIElement] {
            for sheet in sheets where monotonicMs() < deadline {
                crawl(root: sheet)
            }
        }
        crawl(root: win)

        // If focused window was a transient empty popup (e.g. WeCom search dropdown), fall back to main/other windows.
        if candidates.isEmpty, monotonicMs() < deadline {
            if let mainWin, !CFEqual(win, mainWin) {
                crawl(root: mainWin)
            }
            if candidates.isEmpty, let allWins = readAttribute(app, kAXWindowsAttribute) as? [AXUIElement] {
                for other in allWins.prefix(4) where !CFEqual(other, win) && monotonicMs() < deadline {
                    crawl(root: other)
                    if !candidates.isEmpty { break }
                }
            }
        }

        if !sawWebArea { candidates += browserTabs }
        let ranking = candidates.map {
            ControlRanking.Item(role: $0.role, title: $0.title, isFocused: $0.isFocused, inWeb: $0.inWeb)
        }
        let ordered = ControlRanking.order(ranking, limit: maxElements ?? ranking.count, query: query).map { candidates[$0] }

        var resolved: [ResolvedElement] = []
        for item in ordered {
            // Clip symmetrically so the model center stays aligned with the AX press point.
            let dx = min(item.box.width / 2, item.box.midX - referenceRect.minX, referenceRect.maxX - item.box.midX)
            let dy = min(item.box.height / 2, item.box.midY - referenceRect.minY, referenceRect.maxY - item.box.midY)
            let visible = CGRect(x: item.box.midX - dx, y: item.box.midY - dy, width: 2 * dx, height: 2 * dy)
            let nx = clamp1000((visible.minX - referenceRect.minX) / referenceRect.width * 1000)
            let ny = clamp1000((visible.minY - referenceRect.minY) / referenceRect.height * 1000)
            let nw = clamp1000(visible.width / referenceRect.width * 1000)
            let nh = clamp1000(visible.height / referenceRect.height * 1000)
            let model = WindowElement(
                id: resolved.count + 1,
                role: item.role,
                title: item.title,
                value: item.value,
                enabled: item.enabled,
                x: nx, y: ny, width: nw, height: nh
            )
            resolved.append(ResolvedElement(model: model, screenRect: item.box, axElement: item.element, inWeb: item.inWeb))
        }

        return AccessibilitySnapshot(
            windowRect: referenceRect,
            elements: resolved,
            focusedField: focusedFieldDesc,
            activeURL: activeURL
        )
    }

    private static func cleanText(_ raw: String, limit: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= limit { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }

    private static func clamp1000(_ value: CGFloat) -> Int {
        Int(min(1000, max(0, value.rounded())))
    }
}
