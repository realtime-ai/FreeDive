import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import OhMyDiveCore
import UniformTypeIdentifiers

#if os(iOS) && canImport(ScreenCaptureKit)
import ScreenCaptureKit

/// iOS 27+ 主 App 进程内 ScreenCaptureKit 截帧管理器：
/// 彻底移除 ReplayKit BroadcastExtension，主 App 直接通过 SCContentSharingPicker + SCStream
/// 在前台与后台（UIBackgroundModes: screen-capture）实时接收全系统视频帧，
/// 兼容 BiPlanar YUV (420v/420f) 与 BGRA 像素格式，经 2fps 节流 + 32×64 帧差去重 + 540px JPEG 压缩，
/// 同步回传主会话供端侧 Vision OCR 与 AI 规划使用。
@MainActor
final class InProcessScreenCaptureManager: NSObject {
    private let store: DiveSessionStore
    private let sampleQueue = DispatchQueue(label: "cc.dot.ohmydive.screencapture", qos: .userInitiated)
    private let processor = FrameProcessor()
    private var stream: SCStream?

    init(store: DiveSessionStore) {
        self.store = store
        super.init()
    }

    func presentSystemPicker() {
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            store.statusBanner = "当前环境暂不支持系统屏幕共享选择器，请使用真机 iOS 27+ 或开启 Demo 模式。"
            return
        }
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        config.showsCameraControl = false
        picker.defaultConfiguration = config
        picker.isActive = true
        picker.add(self)
        picker.present()
    }

    func stopCapture() async {
        processor.invalidate()
        guard let activeStream = stream else {
            store.stopScreenShareSession()
            return
        }
        stream = nil
        store.stopScreenShareSession()
        try? await activeStream.stopCapture()
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
    }

    private func startStream(with filter: SCContentFilter) {
        let config = SCStreamConfiguration()
        config.width = 540
        config.height = 1170
        config.capturesAudio = false

        let uploadEndpoint: URL? = store.cloudConfig.uploadFramesToCloud ? store.cloudConfig.endpoint : nil
        let epoch = store.beginScreenShareEpoch()

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        let streamID = ObjectIdentifier(newStream)
        processor.activate(epoch: epoch, streamID: streamID, uploadEndpoint: uploadEndpoint)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            self.stream = newStream
            Task {
                do {
                    try await newStream.startCapture()
                    await MainActor.run {
                        guard self.stream === newStream, self.store.screenShareEpoch == epoch else { return }
                        self.store.startScreenShareSession()
                    }
                } catch {
                    await MainActor.run {
                        guard self.stream === newStream else { return }
                        self.processor.invalidate()
                        self.stream = nil
                        self.store.statusBanner = "启动 ScreenCaptureKit 失败：\(error.localizedDescription)"
                        self.store.stopScreenShareSession()
                    }
                }
            }
        } catch {
            processor.invalidate()
            store.statusBanner = "配置 ScreenCaptureKit 输出失败：\(error.localizedDescription)"
        }
    }
}

extension InProcessScreenCaptureManager: @preconcurrency SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            store.statusBanner = "已取消屏幕共享选择"
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            if let activeStream = self.stream {
                self.processor.invalidate()
                self.stream = nil
                let switchEpoch = self.store.beginScreenShareEpoch()
                try? await activeStream.stopCapture()
                guard self.store.screenShareEpoch == switchEpoch else { return }
            }
            startStream(with: filter)
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in
            store.statusBanner = "屏幕共享选择器拉起失败：\(error.localizedDescription)"
        }
    }
}

extension InProcessScreenCaptureManager: @preconcurrency SCStreamDelegate, SCStreamOutput {
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let stoppedID = ObjectIdentifier(stream)
        Task { @MainActor in
            // 仅处理当前活跃流的停止回调，忽略已被替换旧流的晚到事件
            guard let active = self.stream, ObjectIdentifier(active) == stoppedID else { return }
            self.processor.invalidate()
            self.stream = nil
            store.stopScreenShareSession()
            store.statusBanner = "屏幕共享已结束：\(error.localizedDescription)"
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let streamID = ObjectIdentifier(stream)
        if let update = processor.process(sampleBuffer: sampleBuffer, streamID: streamID) {
            Task { @MainActor in
                guard let active = self.stream, ObjectIdentifier(active) == streamID else { return }
                self.store.recordCapturedFrame(
                    sent: update.sent,
                    width: update.width,
                    height: update.height,
                    jpegData: update.jpegData,
                    frameHash: update.frameHash,
                    shareEpoch: update.epoch
                )
            }
        }
    }
}

/// 隔离在采样队列上的 2fps 节流 + 帧差检测（兼容 YUV 420v/420f 与 BGRA）+ 540px CoreImage JPEG 压缩器。
private final class FrameProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var diffEngine = FrameDiffEngine()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let maxTargetWidth: CGFloat = 540
    private let minIntervalSeconds: CFAbsoluteTime = 0.48 // ~2 fps
    private var lastSampledAt: CFAbsoluteTime = 0
    private var uploadEndpoint: URL?
    private var activeEpoch: UInt64 = 0
    private var activeStreamID: ObjectIdentifier?
    private var isActive: Bool = false

    func activate(epoch: UInt64, streamID: ObjectIdentifier, uploadEndpoint: URL?) {
        lock.lock()
        self.activeEpoch = epoch
        self.activeStreamID = streamID
        self.uploadEndpoint = uploadEndpoint
        self.diffEngine.reset()
        self.lastSampledAt = 0
        self.isActive = true
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        self.isActive = false
        self.activeStreamID = nil
        self.uploadEndpoint = nil
        self.diffEngine.reset()
        lock.unlock()
    }

    struct Update: Sendable {
        let epoch: UInt64
        let sent: Bool
        let width: Int
        let height: Int
        let jpegData: Data?
        let frameHash: UInt64
    }

    func process(sampleBuffer: CMSampleBuffer, streamID: ObjectIdentifier) -> Update? {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard isActive, activeStreamID == streamID else {
            lock.unlock()
            return nil
        }
        if now - lastSampledAt < minIntervalSeconds {
            lock.unlock()
            return nil
        }
        lastSampledAt = now
        let epoch = activeEpoch
        let endpoint = uploadEndpoint
        lock.unlock()

        return autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard width > 0, height > 0 else { return nil }

            let grid: [UInt8]
            if CVPixelBufferIsPlanar(pixelBuffer),
               let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
                let raw = Array(UnsafeBufferPointer(
                    start: yBase.assumingMemoryBound(to: UInt8.self),
                    count: yRowBytes * yH
                ))
                grid = diffEngine.sampleLumaGrid(fromYPlane: raw, width: yW, height: yH, bytesPerRow: yRowBytes)
            } else if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let raw = Array(UnsafeBufferPointer(
                    start: baseAddress.assumingMemoryBound(to: UInt8.self),
                    count: bytesPerRow * height
                ))
                grid = diffEngine.sampleLumaGrid(fromBGRA: raw, width: width, height: height, bytesPerRow: bytesPerRow)
            } else {
                return nil
            }

            let diff = diffEngine.evaluate(lumaGrid: grid)
            let hash = diffEngine.computeFrameHash(lumaGrid: grid)

            guard diff.changed else {
                return Update(epoch: epoch, sent: false, width: width, height: height, jpegData: nil, frameHash: hash)
            }

            guard let jpeg = encodeJPEG(from: pixelBuffer, width: width, height: height, quality: 0.65) else {
                return nil
            }

            lock.lock()
            let stillActive = isActive && activeEpoch == epoch && activeStreamID == streamID
            lock.unlock()
            guard stillActive else { return nil }

            if let endpoint {
                uploadFrameAsync(jpeg, endpoint: endpoint, width: width, height: height)
            }
            return Update(epoch: epoch, sent: true, width: width, height: height, jpegData: jpeg, frameHash: hash)
        }
    }

    private func encodeJPEG(from pixelBuffer: CVPixelBuffer, width: Int, height: Int, quality: CGFloat) -> Data? {
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let scale = min(1.0, maxTargetWidth / CGFloat(width))
        if scale < 0.99 {
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let options: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality
        ]
        return ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options)
    }

    private func uploadFrameAsync(_ jpeg: Data, endpoint: URL, width: Int, height: Int) {
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/frames"))
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue("\(width)", forHTTPHeaderField: "X-Screen-Width")
        request.setValue("\(height)", forHTTPHeaderField: "X-Screen-Height")
        request.httpBody = jpeg
        URLSession.shared.dataTask(with: request).resume()
    }
}
#elseif os(iOS)
/// iOS Simulator 兜底占位实现（iPhoneSimulator SDK 不含 ScreenCaptureKit，保持模拟器全功能可编可测）。
@MainActor
final class InProcessScreenCaptureManager: NSObject {
    private let store: DiveSessionStore

    init(store: DiveSessionStore) {
        self.store = store
        super.init()
    }

    func presentSystemPicker() {
        store.startScreenShareSession()
        store.statusBanner = "模拟器不含 ScreenCaptureKit，已启动模拟看屏状态（真机 iOS 27+ 自动启用进程内采集）"
    }

    func stopCapture() async {
        store.stopScreenShareSession()
    }
}
#endif
