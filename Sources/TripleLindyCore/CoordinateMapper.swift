// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import Foundation

/// Translates between Qwen4's normalized 0–1000 coordinate grid, macOS logical display points,
/// and 32-pixel-aligned capture dimensions for Qwen4 / d3-ultra ViT (`patch=16 * merge=2 = 32`).
public struct CoordinateMapper: Sendable {
    public static let gridMax: Double = 1000.0
    public static let vitStride: Int = 32

    public init() {}

    /// Converts normalized `(x, y)` in `[0, 1000]` to a macOS global logical `CGPoint`
    /// inside `displayBounds`.
    public static func normalizedToDisplayPoint(
        x: Double,
        y: Double,
        displayBounds: CGRect
    ) -> CGPoint {
        let cx = min(max(x, 0.0), gridMax)
        let cy = min(max(y, 0.0), gridMax)
        let px = displayBounds.origin.x + (cx / gridMax) * displayBounds.width
        let py = displayBounds.origin.y + (cy / gridMax) * displayBounds.height
        return CGPoint(x: px.rounded(), y: py.rounded())
    }

    /// Converts a normalized bounding box `(x, y, width, height)` in `[0, 1000]` centered at
    /// `(x, y)` to a display-space `CGRect`.
    public static func normalizedCenterRectToDisplayRect(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        displayBounds: CGRect
    ) -> CGRect {
        let center = normalizedToDisplayPoint(x: x, y: y, displayBounds: displayBounds)
        let w = max(8.0, (min(max(width, 0.0), gridMax) / gridMax) * displayBounds.width)
        let h = max(8.0, (min(max(height, 0.0), gridMax) / gridMax) * displayBounds.height)
        return CGRect(x: center.x - w * 0.5, y: center.y - h * 0.5, width: w, height: h)
    }

    /// Converts a macOS global display `CGPoint` into normalized `[0, 1000]` integers.
    public static func displayPointToNormalized(
        point: CGPoint,
        displayBounds: CGRect
    ) -> (x: Int, y: Int) {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return (0, 0) }
        let nx = ((point.x - displayBounds.origin.x) / displayBounds.width) * gridMax
        let ny = ((point.y - displayBounds.origin.y) / displayBounds.height) * gridMax
        let ix = Int(min(max(nx.rounded(), 0.0), gridMax))
        let iy = Int(min(max(ny.rounded(), 0.0), gridMax))
        return (ix, iy)
    }

    /// Computes a crisp capture resolution whose width and height are exact multiples of 32
    /// (matching Qwen4-VL and d3-ultra ViT `patch_size * spatial_merge_size`) so neither
    /// Sparkle needs to distort the aspect ratio during `smart_resize`.
    ///
    /// On standard displays (`aspect <= 2.1`, e.g. 16:10 / 16:9), scales to `maxWidth`.
    /// On ultrawide / super-ultrawide displays (`aspect > 2.1`, e.g. 21:9 or 32:9 `7680x2160`),
    /// preserves the equivalent 16:10 ViT pixel/token budget (`maxWidth * maxWidth * 0.625`)
    /// so vertical UI text isn't crushed down to ~288px while keeping identical ViT latency.
    public static func alignedCaptureSize(
        sourceWidth: Int,
        sourceHeight: Int,
        maxWidth: Int = 1280
    ) -> (width: Int, height: Int, visualTokens: Int) {
        let sw = max(vitStride, sourceWidth)
        let sh = max(vitStride, sourceHeight)
        let aspect = Double(sw) / Double(sh)
        let effectiveMaxW: Double
        if aspect > 2.1 {
            let targetArea = Double(maxWidth) * (Double(maxWidth) * 0.625)
            effectiveMaxW = min(Double(sw), min(Double(maxWidth) * 2.0, sqrt(targetArea * aspect)))
        } else {
            effectiveMaxW = Double(maxWidth)
        }
        let scale = Double(sw) > effectiveMaxW ? effectiveMaxW / Double(sw) : 1.0
        let rawW = Double(sw) * scale
        let rawH = Double(sh) * scale
        let alignedW = max(vitStride * 4, Int((rawW / Double(vitStride)).rounded()) * vitStride)
        let alignedH = max(vitStride * 4, Int((rawH / Double(vitStride)).rounded()) * vitStride)
        let tokens = (alignedW / vitStride) * (alignedH / vitStride)
        return (alignedW, alignedH, tokens)
    }
}
