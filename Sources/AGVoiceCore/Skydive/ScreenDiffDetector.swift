import CoreGraphics
import Foundation

public struct ScreenFrameFingerprint: Equatable, Sendable {
    public let grid: [UInt8] // 16x16 = 256 luma samples
    public let appBundleId: String?

    public init(grid: [UInt8], appBundleId: String?) {
        self.grid = grid
        self.appBundleId = appBundleId
    }
}

public struct ScreenDiffResult: Equatable, Sendable {
    public let meanDiff: Double
    public let changedCellsRatio: Double
    public let appChanged: Bool
    public let isSignificant: Bool

    public init(meanDiff: Double, changedCellsRatio: Double, appChanged: Bool, isSignificant: Bool) {
        self.meanDiff = meanDiff
        self.changedCellsRatio = changedCellsRatio
        self.appChanged = appChanged
        self.isSignificant = isSignificant
    }
}

/// Fast 16x16 perceptual luma grid diff detector so Autopilot streams ONLY visually meaningful
/// screen steps (skipping static frames, blinking cursors, and clock ticks to save Gemini Live tokens).
public enum ScreenDiffDetector {
    public static let gridSize = 16
    public static let sampleCount = gridSize * gridSize

    public static func fingerprint(cgImage: CGImage, appBundleId: String?) -> ScreenFrameFingerprint {
        var bytes = [UInt8](repeating: 0, count: sampleCount)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        if let ctx = CGContext(
            data: &bytes,
            width: gridSize,
            height: gridSize,
            bitsPerComponent: 8,
            bytesPerRow: gridSize,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) {
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: gridSize, height: gridSize))
        }
        return ScreenFrameFingerprint(grid: bytes, appBundleId: appBundleId)
    }

    public static func compare(
        previous: ScreenFrameFingerprint?,
        current: ScreenFrameFingerprint,
        minMeanDiff: Double = 0.025,
        minChangedCellsRatio: Double = 0.05,
        cellDeltaThreshold: Int = 14
    ) -> ScreenDiffResult {
        guard let previous, previous.grid.count == current.grid.count, !current.grid.isEmpty else {
            return ScreenDiffResult(meanDiff: 1.0, changedCellsRatio: 1.0, appChanged: true, isSignificant: true)
        }

        let appChanged = previous.appBundleId != current.appBundleId
        var sumDiff = 0
        var changedCells = 0
        let n = current.grid.count

        for i in 0..<n {
            let delta = abs(Int(current.grid[i]) - Int(previous.grid[i]))
            sumDiff += delta
            if delta >= cellDeltaThreshold {
                changedCells += 1
            }
        }

        let meanDiff = Double(sumDiff) / (Double(n) * 255.0)
        let changedRatio = Double(changedCells) / Double(n)
        let isSignificant = appChanged || meanDiff >= minMeanDiff || changedRatio >= minChangedCellsRatio

        return ScreenDiffResult(
            meanDiff: meanDiff,
            changedCellsRatio: changedRatio,
            appChanged: appChanged,
            isSignificant: isSignificant
        )
    }
}
