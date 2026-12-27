import CoreGraphics
import Foundation

/// Words that stand next to each other in the picture. An iPhone offers its controls to no other device, so this is what
/// the agent can name.
public struct PhoneTextLine: Equatable, Sendable {
    public let text: String
    /// 0...1 of the picture, origin at the top left.
    public let box: CGRect

    public init(text: String, box: CGRect) {
        self.text = text
        self.box = box
    }

    public var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }

    /// However it is spaced and written.
    public func says(_ words: String) -> Bool { Self.plain(text) == Self.plain(words) }

    static func plain(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.lowercased()
    }
}

/// What the agent sees in one frame: lines from the top to the bottom, numbered from 1.
public struct PhoneScreenText: Equatable, Sendable {
    public static let longest = 90

    public let lines: [PhoneTextLine]

    public init(_ lines: [PhoneTextLine]) {
        self.lines = Array(Self.inReadingOrder(lines).prefix(Self.longest))
    }

    public func line(_ number: Int) -> PhoneTextLine? {
        lines.indices.contains(number - 1) ? lines[number - 1] : nil
    }

    /// The words under a finger, or right next to it.
    public func line(at point: CGPoint) -> PhoneTextLine? {
        lines
            .filter { $0.box.insetBy(dx: -0.03, dy: -0.015).contains(point) }
            .min { Self.distance($0.center, point) < Self.distance($1.center, point) }
    }

    /// The same words after the picture moved. Nil when they are gone or there are several.
    public func find(_ words: String) -> PhoneTextLine? {
        let found = lines.filter { $0.says(words) }
        return found.count == 1 ? found[0] : nil
    }

    /// Positions in thousandths, as the model gives them back.
    public var prompt: String {
        guard !lines.isEmpty else { return "（没有识别到文字，请直接看截图，用坐标操作）" }
        return lines.enumerated().map { index, line in
            let (x, y) = (Int((line.center.x * 1000).rounded()), Int((line.center.y * 1000).rounded()))
            return "#\(index + 1) \"\(line.text.prefix(60))\" (\(x),\(y))"
        }.joined(separator: "\n")
    }

    public var joined: String { lines.map(\.text).joined(separator: "\n") }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    static func inReadingOrder(_ lines: [PhoneTextLine]) -> [PhoneTextLine] {
        var rows: [[PhoneTextLine]] = []
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let first = rows.last?.first,
               abs(line.box.midY - first.box.midY) < min(line.box.height, first.box.height) / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }
    }
}

/// A coarse grey copy of a frame, to tell whether something happened.
public struct PhonePictureGrid: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    public let cells: [UInt8]

    /// A smaller step is noise of the video.
    static let visibleStep = 10

    public init(columns: Int, rows: Int, cells: [UInt8]) {
        self.columns = columns
        self.rows = rows
        self.cells = cells
    }

    /// Part of the picture that changed, without the status bar and its clock. 1 when the phone was turned.
    public func change(since other: PhonePictureGrid) -> Double {
        change(since: other, topFraction: 0.055, bottomFraction: 1.0)
    }

    /// Part of a vertical band `[topFraction, bottomFraction]` that changed. 1 when dimensions differ.
    public func change(since other: PhonePictureGrid, topFraction: Double, bottomFraction: Double) -> Double {
        guard columns == other.columns, rows == other.rows, cells.count == columns * rows,
              other.cells.count == cells.count else { return 1 }
        let startRow = max(0, min(rows, Int((Double(rows) * topFraction).rounded(.up))))
        let endRow = max(startRow, min(rows, Int((Double(rows) * bottomFraction).rounded(.down))))
        let first = columns * startRow
        let last = columns * endRow
        guard first < last, last <= cells.count else { return 0 }
        var changed = 0
        for index in first..<last where abs(Int(cells[index]) - Int(other.cells[index])) >= Self.visibleStep {
            changed += 1
        }
        return Double(changed) / Double(last - first)
    }
}
