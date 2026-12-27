import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import OhMyDiveCore
import UniformTypeIdentifiers

#if os(iOS)
import ScreenCaptureKit

/// iOS 27+ 主 App 进程内 ScreenCaptureKit 截帧管理器：
/// 彻底移除 ReplayKit BroadcastExtension，主 App 直接通过 SCContentSharingPicker + SCStream
/// 在前台与后台（UIBackgroundModes: screen-capture）实时接收全系统视频帧，
/// 经 FrameDiffEngine 32×64 帧差去重与 540px JPEG 压缩后推送至 ohmydive.dot.cc。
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
        var config = SCContentSharingPickerConfiguration()
        config.allowsChangingSelectedContent = true
        picker.defaultConfiguration = config
        picker.isActive = true
        picker.add(self)
        picker.present()
    }

    func stopCapture() async {
        guard let activeStream = stream else {
            store.stopScreenShareSession()
            return
        }
        stream = nil
        try? await activeStream.stopCapture()
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        store.stopScreenShareSession()
    }

    private func startStream(with filter: SCContentFilter) {
        let config = SCStreamConfiguration()
        config.width = 540
        config.height = 1170
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2) // 2 fps 事件驱动采样
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            self.stream = newStream
            processor.reset()
            Task {
                do {
                    try await newStream.startCapture()
                    await MainActor.run {
                        self.store.startScreenShareSession()
                    }
                } catch {
                    await MainActor.run {
                        self.store.statusBanner = "启动 ScreenCaptureKit 失败：\(error.localizedDescription)"
                        self.store.stopScreenShareSession()
                    }
                }
            }
        } catch {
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
                try? await activeStream.updateContentFilter(filter)
            } else {
                startStream(with: filter)
            }
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in
            store.statusBanner = "屏幕共享选择器拉起失败：\(error.localizedDescription)"
        }
    }
}

extension InProcessScreenCaptureManager: @preconcurrency SCStreamDelegate, @preconcurrency SCStreamOutput {
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            self.stream = nil
            store.stopScreenShareSession()
            store.statusBanner = "屏幕共享已结束：\(error.localizedDescription)"
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let endpoint = store.cloudConfig.endpoint
        if let update = processor.process(sampleBuffer: sampleBuffer, uploadEndpoint: endpoint) {
            Task { @MainActor in
                self.store.recordCapturedFrame(
                    sent: update.sent,
                    width: update.width,
                    height: update.height
                )
            }
        }
    }
}

/// 隔离在采样队列上的帧差检测 + 540p JPEG 压缩上传器（无主线程阻塞）
private final class FrameProcessor: @unchecked Sendable {
    private var diffEngine = FrameDiffEngine()
    private let maxTargetWidth = 540

    func reset() {
        diffEngine.reset()
    }

    struct Update: Sendable {
        let sent: Bool
        let width: Int
        let height: Int
    }

    func process(sampleBuffer: CMSampleBuffer, uploadEndpoint: URL) -> Update? {
        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

            let rawBytes = Array(UnsafeBufferPointer(
                start: baseAddress.assumingMemoryBound(to: UInt8.self),
                count: bytesPerRow * height
            ))
            let grid = diffEngine.sampleLumaGrid(fromBGRA: rawBytes, width: width, height: height, bytesPerRow: bytesPerRow)
            let diff = diffEngine.evaluate(lumaGrid: grid)

            guard diff.changed else {
                return Update(sent: false, width: width, height: height)
            }

            if let jpeg = encodeJPEG(from: pixelBuffer, targetWidth: maxTargetWidth, quality: 0.65) {
                uploadFrameAsync(jpeg, endpoint: uploadEndpoint, width: width, height: height)
                return Update(sent: true, width: width, height: height)
            }
            return nil
        }
    }

    private func encodeJPEG(from pixelBuffer: CVPixelBuffer, targetWidth: Int, quality: CGFloat) -> Data? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let scale = min(1.0, Double(targetWidth) / Double(width))
        let outW = max(1, Int((Double(width) * scale).rounded()))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let srcCtx = CGContext(
            data: srcBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ),
        let fullImage = srcCtx.makeImage(),
        let dstCtx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        dstCtx.interpolationQuality = .medium
        dstCtx.draw(fullImage, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        guard let scaled = dstCtx.makeImage() else { return nil }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }

    private func uploadFrameAsync(_ jpeg: Data, endpoint: URL, width: Int, height: Int) {
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/frames"))
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue("\(width)", forHTTPHeaderField: "X-Screen-Width")
        request.setValue("\(height)", forHTTPHeaderField: "X-Screen-Height")
        request.httpBody = jpeg
        URLSession.shared.dataTask(with: request).resume()
    }
}
#endif
