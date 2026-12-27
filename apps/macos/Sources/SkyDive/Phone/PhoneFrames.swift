import AVFoundation
import CoreImage
import DiveCore
import Vision
import os

/// Shows every frame, and keeps the newest one for the agent.
final class PhoneFrames: @unchecked Sendable {
    /// What the capture delivers. Only read after it is made.
    struct Frame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let time: TimeInterval
    }

    let layer = AVSampleBufferDisplayLayer()
    /// Unlike the layer, for any thread.
    private let renderer: AVSampleBufferVideoRenderer
    private let newest = OSAllocatedUnfairLock<Frame?>(uncheckedState: nil)

    init() {
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resize
    }

    var latest: Frame? { newest.withLockUnchecked { $0 } }

    /// Capture queue.
    func show(_ buffer: CVPixelBuffer, at time: CMTime) {
        newest.withLockUnchecked { $0 = Frame(buffer: buffer, time: ProcessInfo.processInfo.systemUptime) }
        guard let format = try? CMVideoFormatDescription(imageBuffer: buffer),
              let sample = try? CMSampleBuffer(
                imageBuffer: buffer, formatDescription: format,
                sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time,
                                                 decodeTimeStamp: .invalid)) else { return }
        sample.sampleAttachments[0][.displayImmediately] = true
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    func clear() {
        newest.withLockUnchecked { $0 = nil }
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}

extension PhoneFrames.Frame {
    /// The brightness of 48 columns. The first plane of a 420 frame is the brightness.
    var grid: PhonePictureGrid {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let (width, height) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        guard CVPixelBufferGetPlaneCount(buffer) > 0, width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self)
        else { return PhonePictureGrid(columns: 0, rows: 0, cells: []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let columns = 48
        let rows = max(1, columns * height / width)
        let (stepX, stepY) = (max(1, width / columns / 4), max(1, height / rows / 4))
        var cells = [UInt8]()
        cells.reserveCapacity(columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let (left, top) = (column * width / columns, row * height / rows)
                var sum = 0
                for y in 0..<4 {
                    for x in 0..<4 {
                        sum += Int(base[min(height - 1, top + y * stepY) * stride + min(width - 1, left + x * stepX)])
                    }
                }
                cells.append(UInt8(sum / 16))
            }
        }
        return PhonePictureGrid(columns: columns, rows: rows, cells: cells)
    }

    /// The long side has at most 1280 pixels: enough to read small print, and no more than the model takes in.
    func jpeg(_ context: CIContext, quality: CGFloat = 0.6) throws -> Data {
        var image = CIImage(cvPixelBuffer: buffer)
        let scale = 1280 / max(image.extent.width, image.extent.height)
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(
                of: image, colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// Reads the words on this Mac. The very first time takes up to a minute, while macOS prepares its models.
    func words() async throws -> PhoneScreenText {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            // Chinese has to be first. With English first, Vision takes Chinese words for noise.
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            // Names and codes on a screen are in no dictionary.
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cvPixelBuffer: buffer).perform([request])
            return PhoneScreenText((request.results ?? []).compactMap { found in
                guard let text = found.topCandidates(1).first?.string, !text.isEmpty else { return nil }
                let box = found.boundingBox
                // Vision counts from the bottom.
                return PhoneTextLine(text: text, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
            })
        }.value
    }
}
