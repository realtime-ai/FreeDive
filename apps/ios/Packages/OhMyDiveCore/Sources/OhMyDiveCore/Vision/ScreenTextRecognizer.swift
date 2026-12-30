import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(Vision)
import Vision
#endif

/// 端侧屏幕文字识别抽象（真机与 macOS 默认走 Apple Vision 中英文识别，单测可注入固定桩）。
public protocol ScreenTextRecognizing: Sendable {
    func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine]
}

public enum ScreenOCRFormatter {
    public static let maxPromptLines = 80

    /// 按自然阅读顺序（自上而下、同行自左向右）排列文字行。
    public static func inReadingOrder(_ lines: [ScreenOCRLine]) -> [ScreenOCRLine] {
        var rows: [[ScreenOCRLine]] = []
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let first = rows.last?.first,
               abs(line.box.midY - first.box.midY) < max(0.012, min(line.box.height, first.box.height) * 0.55) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.x < $1.box.x } }
    }

    /// 生成供大模型使用的带千分比坐标的屏幕文字清单（与 LiveHarness 0...1000 网格对齐）。
    public static func formatPrompt(_ lines: [ScreenOCRLine]) -> String {
        let ordered = Array(inReadingOrder(lines).prefix(maxPromptLines))
        guard !ordered.isEmpty else {
            return "（当前未识别到文字，可能尚未开启屏幕共享或页面为纯图片）"
        }
        return ordered.enumerated().map { idx, line in
            let pt = line.centerThousandths
            let clipped = line.text.count > 64 ? String(line.text.prefix(64)) + "…" : line.text
            return "#\(idx + 1) \"\(clipped)\" (\(pt.x),\(pt.y))"
        }.joined(separator: "\n")
    }

    /// 供无网/离线回退模式使用的纯文本摘录。
    public static func plainPreview(_ lines: [ScreenOCRLine], maxLines: Int = 6) -> String {
        let ordered = inReadingOrder(lines)
        guard !ordered.isEmpty else { return "" }
        return ordered.prefix(maxLines).map(\.text).joined(separator: " / ")
    }
}

/// 基于 Apple Vision (`VNRecognizeTextRequest`) 的端侧零依赖中英文屏幕 OCR。
public struct AppleVisionTextRecognizer: ScreenTextRecognizing {
    public init() {}

    public func recognizeText(inJPEG jpegData: Data) async -> [ScreenOCRLine] {
        #if canImport(Vision) && canImport(ImageIO) && canImport(CoreGraphics)
        guard !jpegData.isEmpty,
              let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return []
        }
        return await Task.detached(priority: .userInitiated) {
            Self.recognize(cgImage: cgImage)
        }.value
        #else
        return []
        #endif
    }

    #if canImport(Vision) && canImport(CoreGraphics)
    public static func recognize(cgImage: CGImage) -> [ScreenOCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.015
        request.recognitionLanguages = ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results else { return [] }
        let lines: [ScreenOCRLine] = observations.compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let bb = obs.boundingBox
            // Vision 的原点在左下角，转换为 UI/HID 通用的左上角原点归一化坐标
            let norm = ScreenNormRect(
                x: Double(bb.origin.x),
                y: Double(1.0 - bb.origin.y - bb.size.height),
                width: Double(bb.size.width),
                height: Double(bb.size.height)
            )
            return ScreenOCRLine(text: text, box: norm, confidence: top.confidence)
        }
        return ScreenOCRFormatter.inReadingOrder(lines)
    }
    #endif
}
