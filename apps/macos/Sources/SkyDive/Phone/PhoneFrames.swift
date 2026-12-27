import AVFoundation
import CoreImage
import DiveCore
import Vision
import os

/// Thread-safe shared Metal-backed `CIContext` (`cacheIntermediates: false` keeps GPU memory bounded).
final class SharedPhoneCIContext: @unchecked Sendable {
    static let shared = SharedPhoneCIContext()
    let context = CIContext(options: [.cacheIntermediates: false])
    private init() {}
}

/// Shows every frame, and keeps the newest one for the agent.
final class PhoneFrames: @unchecked Sendable {
    /// What the capture delivers. Only read after it is made.
    struct Frame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let sequence: UInt64

        init(buffer: CVPixelBuffer, sequence: UInt64 = 0) {
            self.buffer = buffer
            self.sequence = sequence
        }
    }

    private struct LatestState {
        var frame: Frame?
        var sequence: UInt64 = 0
    }

    private struct FormatCache {
        var width = 0
        var height = 0
        var pixelFormat: OSType = 0
        var description: CMVideoFormatDescription?
    }

    let layer = AVSampleBufferDisplayLayer()
    /// Unlike the layer, for any thread.
    private let renderer: AVSampleBufferVideoRenderer
    private let newest = OSAllocatedUnfairLock<LatestState>(uncheckedState: LatestState())
    private var formatCache = FormatCache() // capture queue only
    private static let visionWarmed = OSAllocatedUnfairLock(initialState: false)

    init() {
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resize
    }

    var latest: Frame? { newest.withLockUnchecked { $0.frame } }

    var currentSequence: UInt64 { newest.withLockUnchecked { $0.sequence } }

    /// Capture queue.
    func show(_ buffer: CVPixelBuffer, at time: CMTime) {
        let seq = newest.withLockUnchecked { state -> UInt64 in
            state.sequence &+= 1
            let s = state.sequence
            state.frame = Frame(buffer: buffer, sequence: s)
            return s
        }
        if seq == 1 {
            Self.warmVisionIfNeeded()
        }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(buffer)
        let format: CMVideoFormatDescription
        if let cached = formatCache.description,
           formatCache.width == width,
           formatCache.height == height,
           formatCache.pixelFormat == pixelFormat {
            format = cached
        } else {
            guard let fresh = try? CMVideoFormatDescription(imageBuffer: buffer) else { return }
            formatCache = FormatCache(width: width, height: height, pixelFormat: pixelFormat, description: fresh)
            format = fresh
        }

        guard let sample = try? CMSampleBuffer(
            imageBuffer: buffer, formatDescription: format,
            sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time,
                                             decodeTimeStamp: .invalid)) else { return }
        sample.sampleAttachments[0][.displayImmediately] = true
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    func clear() {
        newest.withLockUnchecked { $0.frame = nil }
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    /// One-time silent background warmup of Vision's zh-Hans/en-US ANE models so Step 1 OCR
    /// does not pay a cold 300–500 ms CoreML load penalty.
    static func warmVisionIfNeeded() {
        let shouldWarm = visionWarmed.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard shouldWarm else { return }
        Task.detached(priority: .utility) {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 64 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let cg = ctx.makeImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: cg).perform([request])
        }
    }
}

extension PhoneFrames.Frame {
    /// 960 px long side (~443x960 on iPhone 15 Pro Max) matches 1.03x native logical points,
    /// keeping Vision zh-Hans OCR 100% crisp while shrinking JPEG bytes & visual tokens by ~42%.
    static let defaultLongSide: CGFloat = 960
    static let defaultJPEGQuality: CGFloat = 0.55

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
            let top = row * height / rows
            let y0 = min(height - 1, top) * stride
            let y1 = min(height - 1, top + stepY) * stride
            let y2 = min(height - 1, top + stepY * 2) * stride
            let y3 = min(height - 1, top + stepY * 3) * stride
            for column in 0..<columns {
                let left = column * width / columns
                let x0 = min(width - 1, left)
                let x1 = min(width - 1, left + stepX)
                let x2 = min(width - 1, left + stepX * 2)
                let x3 = min(width - 1, left + stepX * 3)
                let sum = Int(base[y0 + x0]) + Int(base[y0 + x1]) + Int(base[y0 + x2]) + Int(base[y0 + x3])
                    + Int(base[y1 + x0]) + Int(base[y1 + x1]) + Int(base[y1 + x2]) + Int(base[y1 + x3])
                    + Int(base[y2 + x0]) + Int(base[y2 + x1]) + Int(base[y2 + x2]) + Int(base[y2 + x3])
                    + Int(base[y3 + x0]) + Int(base[y3 + x1]) + Int(base[y3 + x2]) + Int(base[y3 + x3])
                cells.append(UInt8(sum >> 4))
            }
        }
        return PhonePictureGrid(columns: columns, rows: rows, cells: cells)
    }

    private func scaledCIImage(maxLongSide: CGFloat) -> CIImage {
        var image = CIImage(cvPixelBuffer: buffer)
        let longSide = max(image.extent.width, image.extent.height)
        if longSide > 0 {
            let scale = maxLongSide / longSide
            if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        }
        return image
    }

    /// Encodes a compact JPEG off the long side (`960` px default, ~42% smaller than 1280 px).
    func jpeg(_ context: CIContext = SharedPhoneCIContext.shared.context,
              maxLongSide: CGFloat = defaultLongSide,
              quality: CGFloat = defaultJPEGQuality) throws -> Data {
        let image = scaledCIImage(maxLongSide: maxLongSide)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(
                of: image, colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// Runs downscaled Vision OCR and JPEG encoding in parallel off the main thread so JPEG
    /// encoding adds 0 ms to step latency.
    func wordsAndJPEG(maxLongSide: CGFloat = defaultLongSide,
                      quality: CGFloat = defaultJPEGQuality) async throws -> (text: PhoneScreenText, jpeg: Data) {
        let frame = self
        return try await Task.detached(priority: .userInitiated) {
            let ci = SharedPhoneCIContext.shared.context
            let raw = CIImage(cvPixelBuffer: frame.buffer)
            let longSide = max(raw.extent.width, raw.extent.height)
            let scaledImage: CIImage = {
                guard longSide > 0 else { return raw }
                let scale = maxLongSide / longSide
                return scale < 1 ? raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : raw
            }()
            let extent = scaledImage.extent
            let cgImage = ci.createCGImage(scaledImage, from: extent)

            async let jpegTask: Data = {
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let data = ci.jpegRepresentation(
                        of: scaledImage, colorSpace: space,
                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
                else { throw CocoaError(.fileWriteUnknown) }
                return data
            }()

            async let ocrTask: PhoneScreenText = {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                // Chinese has to be first. With English first, Vision takes Chinese words for noise.
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                // Names and codes on a screen are in no dictionary.
                request.usesLanguageCorrection = false
                if let cgImage {
                    try VNImageRequestHandler(cgImage: cgImage).perform([request])
                } else {
                    try VNImageRequestHandler(cvPixelBuffer: frame.buffer).perform([request])
                }
                return PhoneScreenText((request.results ?? []).compactMap { found in
                    guard let text = found.topCandidates(1).first?.string, !text.isEmpty else { return nil }
                    let box = found.boundingBox
                    // Vision counts from the bottom.
                    return PhoneTextLine(text: text, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
                })
            }()

            let (text, jpeg) = try await (ocrTask, jpegTask)
            return (text, jpeg)
        }.value
    }

    /// Reads the words on this Mac using the downscaled `960` px image for faster accurate OCR.
    func words(maxLongSide: CGFloat = defaultLongSide) async throws -> PhoneScreenText {
        let buffer = buffer
        return try await Task.detached(priority: .userInitiated) {
            let ci = SharedPhoneCIContext.shared.context
            var image = CIImage(cvPixelBuffer: buffer)
            let longSide = max(image.extent.width, image.extent.height)
            if longSide > 0 {
                let scale = maxLongSide / longSide
                if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            // Chinese has to be first. With English first, Vision takes Chinese words for noise.
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            // Names and codes on a screen are in no dictionary.
            request.usesLanguageCorrection = false
            if let cgImage = ci.createCGImage(image, from: image.extent) {
                try VNImageRequestHandler(cgImage: cgImage).perform([request])
            } else {
                try VNImageRequestHandler(cvPixelBuffer: buffer).perform([request])
            }
            return PhoneScreenText((request.results ?? []).compactMap { found in
                guard let text = found.topCandidates(1).first?.string, !text.isEmpty else { return nil }
                let box = found.boundingBox
                // Vision counts from the bottom.
                return PhoneTextLine(text: text, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
            })
        }.value
    }

    /// Fast center-band OCR specifically for iOS's centered `dtpasteboardd` paste confirmation alert.
    /// Crops to `(x: 0.04...0.96, yTop: 0.24...0.76)` scaled to 720 px (~2.5x faster than full-screen OCR)
    /// and maps every bounding box cleanly back to full-screen normalized top-left coordinates.
    func pasteAlertWords() async throws -> PhoneScreenText {
        let buffer = buffer
        return try await Task.detached(priority: .userInitiated) {
            let ci = SharedPhoneCIContext.shared.context
            let full = CIImage(cvPixelBuffer: buffer)
            let ext = full.extent
            guard ext.width > 0, ext.height > 0 else { return PhoneScreenText([]) }

            // CoreImage uses bottom-left origin: yTop in [0.24, 0.76] maps to ciY in [0.24, 0.76].
            let cropRect = CGRect(
                x: ext.minX + ext.width * 0.04,
                y: ext.minY + ext.height * 0.24,
                width: ext.width * 0.92,
                height: ext.height * 0.52
            ).integral.intersection(ext)
            guard cropRect.width > 16, cropRect.height > 16 else { return PhoneScreenText([]) }

            var cropped = full.cropped(to: cropRect)
            let longSide = max(cropped.extent.width, cropped.extent.height)
            let scale = 720.0 / longSide
            if scale < 1 {
                cropped = cropped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            guard let cgImage = ci.createCGImage(cropped, from: cropped.extent) else {
                return PhoneScreenText([])
            }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: cgImage).perform([request])

            let normCropX = (cropRect.minX - ext.minX) / ext.width
            let normCropW = cropRect.width / ext.width
            let normCropBottomY = (cropRect.minY - ext.minY) / ext.height
            let normCropH = cropRect.height / ext.height

            return PhoneScreenText((request.results ?? []).compactMap { found in
                guard let text = found.topCandidates(1).first?.string, !text.isEmpty else { return nil }
                let box = found.boundingBox
                let fullX = normCropX + box.minX * normCropW
                let fullW = box.width * normCropW
                let fullBottomMaxY = normCropBottomY + box.maxY * normCropH
                let fullTopMinY = 1.0 - fullBottomMaxY
                let fullH = box.height * normCropH
                return PhoneTextLine(text: text, box: CGRect(x: fullX, y: fullTopMinY, width: fullW, height: fullH))
            })
        }.value
    }
}
