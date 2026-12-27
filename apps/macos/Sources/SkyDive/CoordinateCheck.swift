import LiveHarness
import AppKit
import ScreenCaptureKit
import DiveCore

/// No model, input events or files. Independent pixel measurement of AX alignment.
@MainActor
enum CoordinateCheck {
    private final class Marker: NSButton {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.magenta.setFill()
            bounds.fill()
        }
    }

    static func run() async throws {
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { throw Failure("需要辅助功能和录屏权限") }
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else { throw Failure("缺少显示器编号") }
            let area = screen.visibleFrame.insetBy(dx: 80, dy: 90)
            let window = NSWindow(contentRect: area, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.title = "OhMyDive · AX 校准"
            window.backgroundColor = .black
            for (i, fraction) in [0.08, 0.50, 0.92].enumerated() {
                let marker = Marker(frame: CGRect(x: (area.width * fraction).rounded() - 32,
                                                  y: (area.height * fraction).rounded() - 20, width: 64, height: 40))
                marker.title = "marker-\(i)"
                window.contentView?.addSubview(marker)
            }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(350))
            let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let pid = ProcessInfo.processInfo.processIdentifier
            guard let own = list.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) && $0.owningApplication?.processID == pid }),
                  let display = list.displays.first(where: { $0.displayID == id.uint32Value }) else { throw Failure("未找到校准窗口") }
            for full in [true, false] {
                let stream = ScreenChangeStream()
                let rect = full ? display.frame : own.frame
                if full { try await stream.start(display: display, excludingApp: nil, testWindow: own) }
                else { try await stream.start(window: own) }
                try? await Task.sleep(for: .milliseconds(600))
                let frame = stream.latestLiveFrame
                if !full { await stream.stop() }
                guard let frame else { throw Failure("无截图") }
                let ax = try await AccessibilityReader.readForDecision(pid: pid, fallbackRect: rect)
                let markers = ax.elements.filter { $0.model.title.hasPrefix("marker-") }.sorted { $0.screenRect.midX < $1.screenRect.midX }
                print("display=\(id) scale=\(screen.backingScaleFactor) full=\(full) rect=\(rect) raw=\(frame.image.width)x\(frame.image.height) markers=\(markers.count)")
                guard markers.count == 3 else { throw Failure("AX 校准点不完整") }
                let input = InputController(takeover: TakeoverMonitor())
                for width: CGFloat in [960, 1120] {
                    let data = try frame.encodeJPEG(context: CIContext(), maxWidth: width, quality: width == 960 ? 0.6 : 0.7)
                    guard let image = NSBitmapImageRep(data: data) else { throw Failure("解码失败") }
                    let points = try centroids(image)
                    var axError = 0.0, clickError = 0.0
                    for (marker, px) in zip(markers, points) {
                        let x = px.x / CGFloat(image.pixelsWide), y = px.y / CGFloat(image.pixelsHigh)
                        let target = try input.resolvePoint(elementId: nil, x: Int((x*1000).rounded()), y: Int((y*1000).rounded()), snapshot: ax, windowFrame: rect)
                        if width == 960 { print("marker", marker.model.title, marker.screenRect, "image", px, "target", target) }
                        axError = max(axError, hypot((x - Double(marker.model.centerX)/1000)*rect.width, (y - Double(marker.model.centerY)/1000)*rect.height))
                        clickError = max(clickError, hypot(target.x - marker.screenRect.midX, target.y - marker.screenRect.midY))
                    }
                    print(String(format: "jpeg=%dx%d maxAXGridErrorPt=%.2f maxClickErrorPt=%.2f", image.pixelsWide, image.pixelsHigh, axError, clickError))
                    guard max(axError, clickError) < 7 else { throw Failure("校准偏差过大") }
                }
                // Exercise the optional numbered image without sending it to a provider.
                let markStart = monotonicMs()
                guard let marked = ScreenMarks.render(frame.image, snapshot: ax, maxWidth: 960, quality: 0.60),
                      let decoded = NSBitmapImageRep(data: marked.jpeg),
                      markers.allSatisfy({ item in marked.marks.contains(where: { $0.id == item.model.id }) }) else {
                    throw Failure("校准点未正确标号")
                }
                let markMS = monotonicMs() - markStart
                let markedPoints = try centroids(decoded)
                for (marker, px) in zip(markers, markedPoints) {
                    guard let mark = marked.marks.first(where: { $0.id == marker.model.id }),
                          abs(mark.box.midY - px.y) <= 2, mark.box.maxX < px.x,
                          let rgb = decoded.colorAt(x: Int(mark.box.minX+2), y: Int(mark.box.minY+2))?.usingColorSpace(.sRGB),
                          rgb.redComponent > rgb.greenComponent + 0.15 else { throw Failure("编号图像与 AX 未对齐") }
                }
                print(String(format: "PASS: numbered JPEG aligned, render+decode=%.2fms", markMS))
                guard let edge = TargetGeometry.point(1000, 1000, in: rect), rect.contains(edge),
                      !rect.contains(CGPoint(x: rect.maxX, y: rect.maxY)),
                      TargetGeometry.windowMatches(own.windowID, rect: own.frame) else {
                    throw Failure("显示边界或窗口位置校验失败")
                }
                if full {
                    guard let button = window.contentView?.subviews.compactMap({ $0 as? Marker }).first(where: { $0.title == "marker-1" }) else {
                        throw Failure("缺少测试按钮")
                    }
                    let pos = button.frame.origin
                    let old = markers[1]
                    let center = CGPoint(x: old.screenRect.midX, y: old.screenRect.midY)
                    guard TargetGeometry.matches(old) else { throw Failure("静止控件被误拦截") }
                    button.setFrameOrigin(CGPoint(x: pos.x + 96, y: pos.y))
                    try await Task.sleep(for: .milliseconds(550))
                    let moved = stream.latestLiveFrame
                    await stream.stop()
                    let other = markers[0].screenRect
                    guard let moved, !TargetGeometry.matches(old),
                          !TargetGeometry.unchanged(at: center, in: rect, from: frame.image, to: moved.image),
                          TargetGeometry.unchanged(at: CGPoint(x: other.midX, y: other.midY), in: rect, from: frame.image, to: moved.image)
                    else { throw Failure("动态目标未能正确区分") }
                    button.setFrameOrigin(pos)
                    print("PASS: moved control 96pt blocked by AX and image, unrelated control accepted; edge=\(edge)")
                } else {
                    let original = window.frame
                    window.setFrame(original.offsetBy(dx: 48, dy: -36), display: true)
                    try await Task.sleep(for: .milliseconds(250))
                    guard !TargetGeometry.windowMatches(own.windowID, rect: own.frame) else { throw Failure("窗口移动未拦截") }
                    window.setFrame(CGRect(x: original.minX, y: original.minY, width: original.width-180, height: original.height), display: true)
                    try await Task.sleep(for: .milliseconds(250))
                    guard !TargetGeometry.windowMatches(own.windowID, rect: own.frame) else { throw Failure("窗口缩放未拦截") }
                    print("PASS: window move (48,36) and resize -180pt rejected")
                }
            }
        }
        print("PASS: coordinate alignment")
    }

    // Identify the three magenta rectangles by horizontal third, without AX hints.
    private static func centroids(_ image: NSBitmapImageRep) throws -> [CGPoint] {
        guard let data = image.bitmapData, image.bitsPerSample == 8, !image.isPlanar, image.samplesPerPixel >= 3 else { throw Failure("JPEG 像素格式异常") }
        var sums = Array(repeating: CGPoint.zero, count: 3), count = [0, 0, 0]
        for y in 0..<image.pixelsHigh {
            let row = data + image.bytesPerRow * y
            for x in 0..<image.pixelsWide {
                let p = row + x * (image.bitsPerPixel / 8)
                if p[0] > 170 && p[1] < 90 && p[2] > 170 {
                    let i = 3*x/image.pixelsWide
                    sums[i].x += CGFloat(x) + 0.5
                    sums[i].y += CGFloat(y) + 0.5
                    count[i] += 1
                }
            }
        }
        guard count.allSatisfy({ $0 > 20 }) else { throw Failure("截图中校准点不完整") }
        return zip(sums, count).map { CGPoint(x: $0.x / CGFloat($1), y: $0.y / CGFloat($1)) }
    }
}
