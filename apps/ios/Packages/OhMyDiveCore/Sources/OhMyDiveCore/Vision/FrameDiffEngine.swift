import Foundation

/// 轻量级 32×64 灰度网格帧差检测器：
/// 用于 ReplayKit 录屏扩展（严格 <25MB 内存限制）判断画面是否真实变化，
/// 屏蔽光标闪烁、状态栏时间跳动等微小抖动，仅在画面显著变化时才压缩并上传云端。
public struct FrameDiffResult: Equatable, Sendable {
    public let changed: Bool
    public let changedRatio: Double
    public let changedCells: Int
    public let totalCells: Int

    public init(changed: Bool, changedRatio: Double, changedCells: Int, totalCells: Int) {
        self.changed = changed
        self.changedRatio = changedRatio
        self.changedCells = changedCells
        self.totalCells = totalCells
    }
}

public struct FrameDiffEngine: Sendable {
    public let gridWidth: Int
    public let gridHeight: Int
    /// 单个网格亮度变化阈值（0..255），默认 12 过滤压缩噪声
    public let pixelDeltaThreshold: UInt8
    /// 触发“画面变化”的最小网格占比，默认 1.0%（过滤光标与时钟跳动）
    public let changedRatioThreshold: Double

    private var previousGrid: [UInt8]?

    public init(
        gridWidth: Int = 32,
        gridHeight: Int = 64,
        pixelDeltaThreshold: UInt8 = 12,
        changedRatioThreshold: Double = 0.01
    ) {
        self.gridWidth = max(1, gridWidth)
        self.gridHeight = max(1, gridHeight)
        self.pixelDeltaThreshold = pixelDeltaThreshold
        self.changedRatioThreshold = changedRatioThreshold
    }

    public mutating func reset() {
        previousGrid = nil
    }

    /// 评估一帧已经降采样到 `gridWidth * gridHeight` 的灰度缓冲
    public mutating func evaluate(lumaGrid: [UInt8]) -> FrameDiffResult {
        let expected = gridWidth * gridHeight
        let count = min(lumaGrid.count, expected)
        guard count > 0 else {
            return FrameDiffResult(changed: false, changedRatio: 0, changedCells: 0, totalCells: expected)
        }

        guard let prev = previousGrid, prev.count == count else {
            previousGrid = Array(lumaGrid.prefix(count))
            return FrameDiffResult(changed: true, changedRatio: 1.0, changedCells: count, totalCells: count)
        }

        var diffCount = 0
        for i in 0..<count {
            let a = Int(lumaGrid[i])
            let b = Int(prev[i])
            if abs(a - b) > Int(pixelDeltaThreshold) {
                diffCount += 1
            }
        }

        let ratio = Double(diffCount) / Double(count)
        let changed = ratio > changedRatioThreshold
        if changed {
            previousGrid = Array(lumaGrid.prefix(count))
        }
        return FrameDiffResult(
            changed: changed,
            changedRatio: ratio,
            changedCells: diffCount,
            totalCells: count
        )
    }

    /// 从任意 BGRA 帧快速抽样生成 `gridWidth * gridHeight` 灰度网格（零额外图像框架依赖）
    public func sampleLumaGrid(fromBGRA bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return [] }
        var grid = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let sy = min(height - 1, (gy * height) / gridHeight)
            let rowOffset = sy * bytesPerRow
            for gx in 0..<gridWidth {
                let sx = min(width - 1, (gx * width) / gridWidth)
                let offset = rowOffset + sx * 4
                if offset + 2 < bytes.count {
                    let b = Int(bytes[offset])
                    let g = Int(bytes[offset + 1])
                    let r = Int(bytes[offset + 2])
                    let luma = (77 * r + 150 * g + 29 * b) >> 8
                    grid[gy * gridWidth + gx] = UInt8(clamping: luma)
                }
            }
        }
        return grid
    }

    /// 从 iOS 27 ScreenCaptureKit 常见的 BiPlanar YUV (420v / 420f) 亮度平面直接抽样灰度网格（零 RGB 转换开销）。
    public func sampleLumaGrid(fromYPlane bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        guard width > 0, height > 0, bytesPerRow >= width else { return [] }
        var grid = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let sy = min(height - 1, (gy * height) / gridHeight)
            let rowOffset = sy * bytesPerRow
            for gx in 0..<gridWidth {
                let sx = min(width - 1, (gx * width) / gridWidth)
                let offset = rowOffset + sx
                if offset < bytes.count {
                    grid[gy * gridWidth + gx] = bytes[offset]
                }
            }
        }
        return grid
    }

    /// 计算量化后的 64-bit 画面感知哈希（跳过顶部状态栏行），供 LiveHarness 看门狗判定画面停滞/推进。
    public func computeFrameHash(lumaGrid: [UInt8], skipTopRows: Int = 2) -> UInt64 {
        guard !lumaGrid.isEmpty else { return 0 }
        let startIndex = min(lumaGrid.count, max(0, skipTopRows) * gridWidth)
        var hash: UInt64 = 0xcbf29ce484222325
        for i in startIndex..<lumaGrid.count {
            let bucket = UInt64(lumaGrid[i] >> 4) // 16 级量化吸收视频编码轻微噪点
            hash ^= bucket
            hash &*= 0x100000001b3
        }
        return hash
    }
}
