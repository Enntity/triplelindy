// SPDX-License-Identifier: Apache-2.0
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCaptureError: Error, LocalizedError, Sendable {
    case permissionDenied
    case noDisplayFound
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required. Enable TripleLindy in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .noDisplayFound:
            return "No active display found to capture."
        case .encodingFailed:
            return "Failed to encode captured frame as JPEG."
        }
    }
}

/// Captures the active macOS display into a 32-pixel-aligned JPEG frame ready for Q435B + SparkScore.
public protocol ScreenCapturer: Sendable {
    func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame
}

/// Native ScreenCaptureKit display capturer that excludes TripleLindy's own pill and overlay
/// windows so our HUD never pollutes the pixels sent to Glitter.
public final class MacScreenCapture: ScreenCapturer, @unchecked Sendable {
    public init() {}

    public func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedWindows = content.windows.filter { win in
            win.owningApplication?.processID == ownPID
        }

        guard let display = selectActiveDisplay(from: content.displays) else {
            throw ScreenCaptureError.noDisplayFound
        }

        let displayBounds = display.frame
        let sized = CoordinateMapper.alignedCaptureSize(
            sourceWidth: display.width,
            sourceHeight: display.height,
            maxWidth: maxWidth
        )

        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cfg = SCStreamConfiguration()
        cfg.width = sized.width
        cfg.height = sized.height
        cfg.showsCursor = true
        cfg.capturesAudio = false
        cfg.scalesToFit = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: cfg
        )

        let fingerprint = computeFingerprint(cgImage)
        guard let jpeg = encodeJPEG(cgImage, quality: jpegQuality) else {
            throw ScreenCaptureError.encodingFailed
        }

        return CapturedFrame(
            jpegData: jpeg,
            width: cgImage.width,
            height: cgImage.height,
            displayBounds: displayBounds,
            capturedAt: Date(),
            fingerprint: fingerprint
        )
    }

    private func selectActiveDisplay(from displays: [SCDisplay]) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }
        // Match the display that currently contains the pointer, falling back to main display.
        if let loc = CGEvent(source: nil)?.location {
            if let hit = displays.first(where: { $0.frame.contains(loc) }) {
                return hit
            }
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.25), 0.95),
        ]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Computes a fast 64-bit FNV-1a fingerprint over a 16x16 coarse luminance sample so we can
    /// detect static/unchanged screens without decoding full frames.
    private func computeFingerprint(_ image: CGImage) -> UInt64 {
        let grid = 16
        var pixels = [UInt8](repeating: 0, count: grid * grid)
        guard let ctx = CGContext(
            data: &pixels,
            width: grid,
            height: grid,
            bitsPerComponent: 8,
            bytesPerRow: grid,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: grid, height: grid))

        var hash: UInt64 = 14695981039346656037
        for b in pixels {
            // Quantize to 4-bit bins to tolerate minor cursor/antialiasing shimmer.
            let q = b >> 4
            hash ^= UInt64(q)
            hash &*= 1099511628211
        }
        return hash
    }
}
