// SPDX-License-Identifier: Apache-2.0
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Metal
import os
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

/// Breakdown of Mac-side capture and encode micro-timings for telemetry and benchmarking.
public struct CaptureMicroTiming: Equatable, Sendable {
    public var usedContinuousStream: Bool
    public var isFoveated: Bool
    public var acquireMs: Double
    public var encodeActionMs: Double
    public var encodeWatchMs: Double
    public var diffDelta: Double
    public var actionBytes: Int
    public var watchBytes: Int

    public init(
        usedContinuousStream: Bool = false,
        isFoveated: Bool = false,
        acquireMs: Double = 0,
        encodeActionMs: Double = 0,
        encodeWatchMs: Double = 0,
        diffDelta: Double = 0,
        actionBytes: Int = 0,
        watchBytes: Int = 0
    ) {
        self.usedContinuousStream = usedContinuousStream
        self.isFoveated = isFoveated
        self.acquireMs = acquireMs
        self.encodeActionMs = encodeActionMs
        self.encodeWatchMs = encodeWatchMs
        self.diffDelta = diffDelta
        self.actionBytes = actionBytes
        self.watchBytes = watchBytes
    }
}

/// Lightweight (~0.05 ms) snapshot of foreground window & luma state used by TripleLindy's
/// state-bound input freshness guard to abort stale clicks/drags when focus shifts mid-inference.
public struct WindowStateToken: Equatable, Sendable {
    public var frontmostPID: pid_t
    public var frontmostApp: String
    public var frontmostWindowBounds: CGRect
    public var frameSequence: UInt64
    public var luma: LumaGrid?

    public static let empty = WindowStateToken(
        frontmostPID: 0,
        frontmostApp: "",
        frontmostWindowBounds: .zero,
        frameSequence: 0,
        luma: nil
    )

    public init(
        frontmostPID: pid_t = 0,
        frontmostApp: String = "",
        frontmostWindowBounds: CGRect = .zero,
        frameSequence: UInt64 = 0,
        luma: LumaGrid? = nil
    ) {
        self.frontmostPID = frontmostPID
        self.frontmostApp = frontmostApp
        self.frontmostWindowBounds = frontmostWindowBounds
        self.frameSequence = frameSequence
        self.luma = luma
    }

    /// Returns a human-readable staleness reason if the desktop shifted materially since this
    /// token was captured, or `nil` when safe to dispatch the input event.
    public func staleReason(
        comparedTo current: WindowStateToken,
        checkLuma: Bool = true,
        minLumaDrift: Double = 0.09
    ) -> String? {
        if frontmostPID != 0 && current.frontmostPID != 0 && frontmostPID != current.frontmostPID {
            let oldName = frontmostApp.isEmpty ? "PID \(frontmostPID)" : frontmostApp
            let newName = current.frontmostApp.isEmpty ? "PID \(current.frontmostPID)" : current.frontmostApp
            return "frontmost app changed from \(oldName) to \(newName)"
        }
        if !frontmostWindowBounds.isEmpty && !current.frontmostWindowBounds.isEmpty {
            let moved = abs(frontmostWindowBounds.origin.x - current.frontmostWindowBounds.origin.x) > 48
                || abs(frontmostWindowBounds.origin.y - current.frontmostWindowBounds.origin.y) > 48
                || abs(frontmostWindowBounds.width - current.frontmostWindowBounds.width) > 48
                || abs(frontmostWindowBounds.height - current.frontmostWindowBounds.height) > 48
            if moved {
                return "active window moved or resized before action landed"
            }
        }
        if checkLuma, let base = luma, let cur = current.luma {
            let delta = cur.meanAbsDelta(from: base)
            if delta >= minLumaDrift {
                return String(format: "screen visibly changed (delta=%.2f) before click landed", delta)
            }
        }
        return nil
    }
}

/// Active frontmost-window capture crop used by foveated capture (`SCStreamConfiguration.sourceRect`).
public struct FoveaRegion: Equatable, Sendable {
    public var rect: CGRect
    public var appName: String
    public var displayBounds: CGRect
    public var displayID: CGDirectDisplayID

    public init(
        rect: CGRect,
        appName: String,
        displayBounds: CGRect,
        displayID: CGDirectDisplayID = CGMainDisplayID()
    ) {
        self.rect = rect
        self.appName = appName
        self.displayBounds = displayBounds
        self.displayID = displayID
    }
}

/// Captures the active macOS display into 32-pixel-aligned JPEG frame(s) ready for Q435B + SparkScore.
public protocol ScreenCapturer: Sendable {
    func startStreamIfSupported(maxWidth: Int) async
    func stopStream() async
    func currentFrameSequence() -> UInt64
    /// Lightweight (~0.05 ms) snapshot of active window & luma state for state-bound input gating.
    func captureWindowStateToken() -> WindowStateToken
    /// Waits for a visible screen update after an action (event-driven settle instead of blind sleep).
    func waitForVisualChange(afterSequence: UInt64, minDelta: Double, settleMs: Int, timeoutMs: Int) async -> Double
    /// Returns a padded global display rect around the active frontmost window when foveating yields
    /// meaningfully higher effective text resolution than capturing the entire display.
    func activeWindowFovea(padding: CGFloat) -> FoveaRegion?
    func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame
    func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming)
    func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double,
        focusRect: CGRect?,
        focusedAppName: String
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming)
}

public extension ScreenCapturer {
    func startStreamIfSupported(maxWidth: Int) async {}
    func stopStream() async {}
    func currentFrameSequence() -> UInt64 { 0 }
    func captureWindowStateToken() -> WindowStateToken { .empty }
    func activeWindowFovea(padding: CGFloat) -> FoveaRegion? { nil }
    func waitForVisualChange(afterSequence: UInt64, minDelta: Double, settleMs: Int, timeoutMs: Int) async -> Double {
        try? await Task.sleep(nanoseconds: UInt64(max(20, min(settleMs, timeoutMs))) * 1_000_000)
        return 0
    }
    func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming) {
        let f = try await captureActiveDisplay(maxWidth: actionMaxWidth, jpegQuality: actionQuality)
        return (f, f, CaptureMicroTiming(actionBytes: f.jpegData.count, watchBytes: f.jpegData.count))
    }
    func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double,
        focusRect: CGRect?,
        focusedAppName: String
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming) {
        try await captureDualScale(
            actionMaxWidth: actionMaxWidth,
            actionQuality: actionQuality,
            watchMaxWidth: watchMaxWidth,
            watchQuality: watchQuality
        )
    }
}

/// Fast strided luma thumbnail (32×18 = 576 bytes) computed directly on a BGRA `CVPixelBuffer`
/// with zero intermediate `CGContext` allocations (~0.08 ms on Apple Silicon).
public struct LumaGrid: Equatable, Sendable {
    public static let cols = 32
    public static let rows = 18
    public static let count = cols * rows
    public var samples: [UInt8]
    public var fingerprint: UInt64

    public init(samples: [UInt8], fingerprint: UInt64) {
        self.samples = samples
        self.fingerprint = fingerprint
    }

    /// Mean absolute normalized luminance delta in `[0.0, 1.0]` between two frames.
    public func meanAbsDelta(from other: LumaGrid) -> Double {
        guard samples.count == other.samples.count, !samples.isEmpty else { return 1.0 }
        var sum = 0
        for i in 0..<samples.count {
            sum += abs(Int(samples[i]) - Int(other.samples[i]))
        }
        return Double(sum) / (Double(samples.count) * 255.0)
    }

    public static func fromBGRA(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> LumaGrid {
        var out = [UInt8](repeating: 0, count: count)
        var hash: UInt64 = 14695981039346656037
        guard width > 0, height > 0 else {
            return LumaGrid(samples: out, fingerprint: 0)
        }
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / cols)
        let stepY = max(1, height / rows)
        let offX = stepX / 2
        let offY = stepY / 2

        var idx = 0
        for r in 0..<rows {
            let y = min(height - 1, r * stepY + offY)
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            for c in 0..<cols {
                let x = min(width - 1, c * stepX + offX)
                let p = rowPtr.advanced(by: x * 4)
                // Fast integer Rec.601 luma from BGRA: (29*B + 150*G + 77*R) >> 8
                let yVal = UInt8((29 &* Int(p[0]) &+ 150 &* Int(p[1]) &+ 77 &* Int(p[2])) >> 8)
                out[idx] = yVal
                idx += 1
                hash ^= UInt64(yVal >> 4)
                hash &*= 1099511628211
            }
        }
        return LumaGrid(samples: out, fingerprint: hash)
    }

    /// Ultra-fast luma grid straight from Plane 0 (pure Y luminance) of a 420f/NV12 `CVPixelBuffer`
    /// with zero RGB conversion math (~0.005 ms on Apple Silicon).
    public static func fromNV12Plane0(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> LumaGrid {
        var out = [UInt8](repeating: 0, count: count)
        var hash: UInt64 = 14695981039346656037
        guard width > 0, height > 0 else {
            return LumaGrid(samples: out, fingerprint: 0)
        }
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / cols)
        let stepY = max(1, height / rows)
        let offX = stepX / 2
        let offY = stepY / 2

        var idx = 0
        for r in 0..<rows {
            let y = min(height - 1, r * stepY + offY)
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            for c in 0..<cols {
                let x = min(width - 1, c * stepX + offX)
                let yVal = rowPtr[x]
                out[idx] = yVal
                idx += 1
                hash ^= UInt64(yVal >> 4)
                hash &*= 1099511628211
            }
        }
        return LumaGrid(samples: out, fingerprint: hash)
    }
}

/// Hardware Metal-backed JPEG encoder reusing a single `MTLDevice` and `CIContext` to encode
/// IOSurface `CVPixelBuffer` frames directly on Apple Silicon GPU in ~2–5 ms.
public final class MetalFrameEncoder: @unchecked Sendable {
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    public init() {
        if let dev = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: dev, options: [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false,
                .priorityRequestLow: false,
            ])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    public func encodeJPEG(
        pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        quality: Double
    ) -> Data? {
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let srcW = ciImage.extent.width
        let srcH = ciImage.extent.height
        if srcW > 0, srcH > 0,
           (Int(srcW.rounded()) != targetWidth || Int(srcH.rounded()) != targetHeight) {
            let sx = CGFloat(targetWidth) / srcW
            let sy = CGFloat(targetHeight) / srcH
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        let q = min(max(quality, 0.25), 0.95)
        return ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q]
        )
    }

    public func encodeJPEG(
        cgImage: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        quality: Double
    ) -> Data? {
        var ciImage = CIImage(cgImage: cgImage)
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        if srcW > 0, srcH > 0,
           (cgImage.width != targetWidth || cgImage.height != targetHeight) {
            let sx = CGFloat(targetWidth) / srcW
            let sy = CGFloat(targetHeight) / srcH
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        let q = min(max(quality, 0.25), 0.95)
        return ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q]
        )
    }
}

/// Micro-optimized ScreenCaptureKit capturer combining:
/// 1. Persistent `SCStream` zero-copy `CVPixelBuffer` ring slot (0 ms IPC on hot path!)
/// 2. Sub-0.2 ms strided BGRA luma grid + frame diff for event-driven post-action settle
/// 3. Metal GPU dual-scale JPEG encoding (`actionMaxWidth` for Q435B + `watchMaxWidth` for SparkScore)
/// 4. Automatic fallback to one-shot `SCScreenshotManager` when stream is inactive.
public final class MacScreenCapture: NSObject, ScreenCapturer, SCStreamOutput, @unchecked Sendable {
    private struct UncheckedBox<T>: @unchecked Sendable {
        var value: T
    }

    private struct FrameSlot {
        var buffer: UncheckedBox<CVPixelBuffer>?
        /// Full bounds of the active `SCDisplay`.
        var displayBounds: CGRect = .zero
        /// Exact global rect that produced `buffer` (fovea crop or full `displayBounds`).
        var capturedBounds: CGRect = .zero
        /// Global rect currently configured on the live `SCStream`.
        var configuredBounds: CGRect = .zero
        var width: Int = 0
        var height: Int = 0
        var capturedAt: Date = .distantPast
        var sequence: UInt64 = 0
        var luma: LumaGrid?
        var deltaFromPrev: Double = 0
        var activeDisplayID: CGDirectDisplayID = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: FrameSlot())
    private let actionEncoder = MetalFrameEncoder()
    private let watchEncoder = MetalFrameEncoder()
    private let streamQueue = DispatchQueue(label: "triplelindy.scstream", qos: .userInteractive)
    private let encodeQueue = DispatchQueue(label: "triplelindy.encode", qos: .userInteractive, attributes: .concurrent)

    private var stream: SCStream?
    private var streamWidth: Int = 0
    private var streamDisplayID: CGDirectDisplayID = 0
    private var streamFullBounds: CGRect = .zero
    private var streamSourceRect: CGRect = .zero
    private var streamTargetWidth: Int = 0
    private var streamTargetHeight: Int = 0

    // Change notification waiter
    private struct WaiterState {
        var continuation: CheckedContinuation<Double, Never>?
        var afterSeq: UInt64 = 0
        var baselineLuma: LumaGrid?
        var minDelta: Double = 0.003
    }
    private let waiterLock = OSAllocatedUnfairLock(initialState: WaiterState())

    public override init() {
        super.init()
    }

    public func currentFrameSequence() -> UInt64 {
        stateLock.withLock { $0.sequence }
    }

    public func captureWindowStateToken() -> WindowStateToken {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        let frontPID = front?.processIdentifier ?? 0
        let appName = front?.localizedName ?? ""
        var winBounds: CGRect = .zero
        if frontPID != 0 && frontPID != ownPID,
           let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in infoList {
                guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber,
                      pidNum.int32Value == frontPID else { continue }
                let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
                guard layer == 0 else { continue }
                if let bd = entry[kCGWindowBounds as String] as? NSDictionary,
                   let rect = CGRect(dictionaryRepresentation: bd),
                   rect.width >= 200, rect.height >= 140 {
                    winBounds = rect
                    break
                }
            }
        }
        let (seq, luma) = stateLock.withLock { ($0.sequence, $0.luma) }
        return WindowStateToken(
            frontmostPID: frontPID == ownPID ? 0 : frontPID,
            frontmostApp: frontPID == ownPID ? "" : appName,
            frontmostWindowBounds: winBounds,
            frameSequence: seq,
            luma: luma
        )
    }

    public func startStreamIfSupported(maxWidth: Int) async {
        let targetDisplay = activeDisplayIDUnderCursor()
        if stream != nil, streamWidth == maxWidth, streamDisplayID == targetDisplay {
            return
        }
        await stopStream()

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let excluded = content.windows.filter { $0.owningApplication?.processID == ownPID }
            guard let display = selectActiveDisplay(from: content.displays) else { return }

            let sized = CoordinateMapper.alignedCaptureSize(
                sourceWidth: display.width,
                sourceHeight: display.height,
                maxWidth: maxWidth
            )
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let cfg = SCStreamConfiguration()
            cfg.width = sized.width
            cfg.height = sized.height
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 20) // 20 fps live cadence (50 ms)
            cfg.queueDepth = 2
            cfg.showsCursor = true
            cfg.capturesAudio = false
            cfg.scalesToFit = true
            cfg.preservesAspectRatio = false
            // 420f NV12 uses 2.67x less memory bandwidth than 32BGRA, gives direct Y plane for
            // LumaGrid diffing, and matches AppleJPEG's native 4:2:0 YCbCr hardware input!
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

            let newStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
            try await newStream.startCapture()

            self.stream = newStream
            self.streamWidth = maxWidth
            self.streamDisplayID = display.displayID
            self.streamFullBounds = display.frame
            self.streamSourceRect = display.frame
            self.streamTargetWidth = sized.width
            self.streamTargetHeight = sized.height
            stateLock.withLock { slot in
                slot.displayBounds = display.frame
                slot.capturedBounds = display.frame
                slot.configuredBounds = display.frame
                slot.activeDisplayID = display.displayID
            }
        } catch {
            self.stream = nil
        }
    }

    public func activeWindowFovea(padding: CGFloat = 32) -> FoveaRegion? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = front.processIdentifier
        guard frontPID != ownPID else { return nil }

        let appName = front.localizedName ?? ""
        let lowerApp = appName.lowercased()
        if lowerApp == "finder" || lowerApp == "dock" || lowerApp == "loginwindow" || lowerApp == "windowserver" {
            return nil
        }

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        var rawWinRect: CGRect?
        for entry in infoList {
            guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  pidNum.int32Value == frontPID else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.1 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 320, rect.height >= 220 else {
                continue
            }
            rawWinRect = rect
            break
        }

        guard let winRect = rawWinRect else { return nil }

        let center = CGPoint(x: winRect.midX, y: winRect.midY)
        var did: CGDirectDisplayID = CGMainDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(center, 1, &did, &count) != .success || count == 0 {
            did = CGMainDisplayID()
        }
        let dispBounds = CGDisplayBounds(did)
        guard dispBounds.width > 0, dispBounds.height > 0 else { return nil }

        // Only foveate when the active window is meaningfully narrower or shorter than the display
        // (e.g. a 1400x950 browser window on a 3840x1080 32:9 monitor, or a tiled window on 4K/5K).
        let clippedWin = winRect.intersection(dispBounds)
        guard !clippedWin.isNull, clippedWin.width >= 320, clippedWin.height >= 220 else { return nil }
        guard clippedWin.width < dispBounds.width * 0.80 || clippedWin.height < dispBounds.height * 0.80 else {
            return nil
        }

        var padded = clippedWin.insetBy(dx: -padding, dy: -padding)
        // If the window sits near the top of the display, extend to the top edge so the macOS menu bar stays visible.
        if padded.minY - dispBounds.minY <= 48 {
            let deltaTop = padded.minY - dispBounds.minY
            padded.origin.y = dispBounds.minY
            padded.size.height += deltaTop
        }
        let clamped = padded.intersection(dispBounds).integral
        guard !clamped.isNull, clamped.width >= 320, clamped.height >= 220 else { return nil }

        return FoveaRegion(
            rect: clamped,
            appName: appName,
            displayBounds: dispBounds,
            displayID: did
        )
    }

    public func stopStream() async {
        cancelPendingWaiter(delta: 0)
        if let active = stream {
            stream = nil
            try? await active.stopCapture()
        }
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let luma: LumaGrid?
        if CVPixelBufferIsPlanar(pb),
           let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            luma = LumaGrid.fromNV12Plane0(baseAddress: yBase, width: yW, height: yH, bytesPerRow: yBpr)
        } else if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            luma = LumaGrid.fromBGRA(baseAddress: base, width: w, height: h, bytesPerRow: bpr)
        } else {
            luma = nil
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)

        let now = Date()
        let pbBox = UncheckedBox(value: pb)
        let (seq, delta) = stateLock.withLock { slot -> (UInt64, Double) in
            let prevDelta: Double
            if let luma, let prev = slot.luma {
                prevDelta = luma.meanAbsDelta(from: prev)
            } else {
                prevDelta = 0
            }
            slot.buffer = pbBox
            slot.width = w
            slot.height = h
            slot.capturedBounds = slot.configuredBounds.isEmpty ? slot.displayBounds : slot.configuredBounds
            slot.capturedAt = now
            slot.sequence &+= 1
            slot.luma = luma
            slot.deltaFromPrev = prevDelta
            return (slot.sequence, prevDelta)
        }

        // Wake event-driven post-action settle waiter as soon as the UI visibly updates!
        let contToResume: (CheckedContinuation<Double, Never>, Double)? = waiterLock.withLock { wState in
            guard let cont = wState.continuation, seq > wState.afterSeq else { return nil }
            let d: Double
            if let curLuma = luma, let baseLuma = wState.baselineLuma {
                d = curLuma.meanAbsDelta(from: baseLuma)
            } else {
                d = delta
            }
            if d >= wState.minDelta {
                wState.continuation = nil
                wState.baselineLuma = nil
                return (cont, d)
            }
            return nil
        }
        if let (cont, d) = contToResume {
            cont.resume(returning: d)
        }
    }

    public func waitForVisualChange(
        afterSequence: UInt64,
        minDelta: Double = 0.003,
        settleMs: Int = 35,
        timeoutMs: Int = 160
    ) async -> Double {
        guard stream != nil else {
            try? await Task.sleep(nanoseconds: UInt64(max(20, min(80, timeoutMs))) * 1_000_000)
            return 0
        }

        let baseline = stateLock.withLock { $0.luma }

        // Already changed since action fired?
        let immediate: Double? = stateLock.withLock { slot in
            if slot.sequence > afterSequence,
               let cur = slot.luma,
               let base = baseline,
               cur.meanAbsDelta(from: base) >= minDelta {
                return cur.meanAbsDelta(from: base)
            }
            return nil
        }
        if let immediate {
            if settleMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(settleMs) * 1_000_000)
            }
            return immediate
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(20, timeoutMs)) * 1_000_000)
            self?.cancelPendingWaiter(delta: 0)
        }
        let detected = await withCheckedContinuation { (cont: CheckedContinuation<Double, Never>) in
            waiterLock.withLock { wState in
                if let old = wState.continuation {
                    old.resume(returning: 0)
                }
                wState.continuation = cont
                wState.afterSeq = afterSequence
                wState.baselineLuma = baseline
                wState.minDelta = minDelta
            }
        }
        timeoutTask.cancel()

        // Wait one brief settle frame after first detected visual change so animations finish painting.
        if detected >= minDelta && settleMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(settleMs) * 1_000_000)
        }
        return detected
    }

    public func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
        let res = try await captureDualScale(
            actionMaxWidth: maxWidth,
            actionQuality: jpegQuality,
            watchMaxWidth: 0,
            watchQuality: jpegQuality
        )
        return res.actionFrame
    }

    public func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming) {
        try await captureDualScale(
            actionMaxWidth: actionMaxWidth,
            actionQuality: actionQuality,
            watchMaxWidth: watchMaxWidth,
            watchQuality: watchQuality,
            focusRect: nil,
            focusedAppName: ""
        )
    }

    public func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double,
        focusRect: CGRect?,
        focusedAppName: String
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming) {
        let t0 = ContinuousClock.now
        let currentDisplay = activeDisplayID(for: focusRect)

        // If our continuous SCStream is active on the target display, dynamically update its
        // `sourceRect` whenever switching between full-display and foveated active-window mode.
        if let active = stream,
           streamDisplayID == currentDisplay,
           !streamFullBounds.isEmpty {
            let desiredGlobal: CGRect
            let isFoveatedNow: Bool
            if let f = focusRect {
                let clipped = f.intersection(streamFullBounds).integral
                if !clipped.isNull, clipped.width >= 200, clipped.height >= 140 {
                    desiredGlobal = clipped
                    isFoveatedNow = !rectsClose(clipped, streamFullBounds, tol: 16)
                } else {
                    desiredGlobal = streamFullBounds
                    isFoveatedNow = false
                }
            } else {
                desiredGlobal = streamFullBounds
                isFoveatedNow = false
            }

            // On 2× Retina displays, allow small zoomed regions (`zoom()`) to sample true 2× Retina
            // backing pixels up to `actionMaxWidth` instead of capping at 1× logical points.
            let retinaScale: CGFloat = isFoveatedNow ? 2.0 : 1.0
            let desiredStreamSize = CoordinateMapper.alignedCaptureSize(
                sourceWidth: Int((desiredGlobal.width * retinaScale).rounded()),
                sourceHeight: Int((desiredGlobal.height * retinaScale).rounded()),
                maxWidth: isFoveatedNow ? max(actionMaxWidth, 896) : max(actionMaxWidth, streamWidth)
            )
            let needsReconfig = !rectsClose(streamSourceRect, desiredGlobal, tol: 16)
                || streamTargetWidth < min(actionMaxWidth, desiredStreamSize.width)

            if needsReconfig {
                let cfg = SCStreamConfiguration()
                cfg.width = desiredStreamSize.width
                cfg.height = desiredStreamSize.height
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 20)
                cfg.queueDepth = 2
                cfg.showsCursor = true
                cfg.capturesAudio = false
                cfg.scalesToFit = true
                cfg.preservesAspectRatio = false
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                if isFoveatedNow {
                    cfg.sourceRect = CGRect(
                        x: desiredGlobal.origin.x - streamFullBounds.origin.x,
                        y: desiredGlobal.origin.y - streamFullBounds.origin.y,
                        width: desiredGlobal.width,
                        height: desiredGlobal.height
                    )
                } else {
                    cfg.sourceRect = .zero
                }

                if (try? await active.updateConfiguration(cfg)) != nil {
                    self.streamSourceRect = desiredGlobal
                    self.streamTargetWidth = desiredStreamSize.width
                    self.streamTargetHeight = desiredStreamSize.height
                    let seqMark = stateLock.withLock { slot -> UInt64 in
                        slot.configuredBounds = desiredGlobal
                        slot.luma = nil
                        return slot.sequence
                    }
                    // Wait briefly (up to ~130 ms) for the first post-reconfig frame to arrive on the stream.
                    for _ in 0..<13 {
                        let ready = stateLock.withLock { slot -> Bool in
                            slot.sequence > seqMark
                                && slot.width == desiredStreamSize.width
                                && slot.height == desiredStreamSize.height
                        }
                        if ready { break }
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
            }
        }

        // Fast path: grab the latest IOSurface CVPixelBuffer straight from our hot SCStream!
        let snapshot = stateLock.withLock { slot -> (UncheckedBox<CVPixelBuffer>?, CGRect, CGRect, Int, Int, Date, UInt64, Double, CGDirectDisplayID) in
            (slot.buffer, slot.capturedBounds, slot.displayBounds, slot.width, slot.height, slot.capturedAt,
             slot.luma?.fingerprint ?? 0, slot.deltaFromPrev, slot.activeDisplayID)
        }

        let expectedRect: CGRect = {
            if let f = focusRect, !snapshot.2.isEmpty {
                let c = f.intersection(snapshot.2).integral
                if !c.isNull, c.width >= 200, c.height >= 140 { return c }
            }
            return snapshot.2
        }()

        if let pb = snapshot.0?.value,
           snapshot.8 == currentDisplay,
           !snapshot.1.isEmpty,
           rectsClose(snapshot.1, expectedRect, tol: 18),
           Date().timeIntervalSince(snapshot.5) < 0.75,
           snapshot.3 >= min(actionMaxWidth, 400) {
            let acquireMs = elapsedMs(since: t0)
            let isFoveatedFrame = !rectsClose(snapshot.1, snapshot.2, tol: 16)
            let srcScale: CGFloat = isFoveatedFrame ? 2.0 : 1.0
            let actionSize = CoordinateMapper.alignedCaptureSize(
                sourceWidth: Int(((snapshot.1.width > 0 ? snapshot.1.width : CGFloat(snapshot.3)) * srcScale).rounded()),
                sourceHeight: Int(((snapshot.1.height > 0 ? snapshot.1.height : CGFloat(snapshot.4)) * srcScale).rounded()),
                maxWidth: actionMaxWidth
            )
            let watchSize: (width: Int, height: Int, visualTokens: Int)? = watchMaxWidth > 0
                ? CoordinateMapper.alignedCaptureSize(
                    sourceWidth: actionSize.width,
                    sourceHeight: actionSize.height,
                    maxWidth: watchMaxWidth
                )
                : nil
            let needSeparateWatch = watchSize != nil
                && (watchSize!.width != actionSize.width || watchSize!.height != actionSize.height)

            // Encode action and watch JPEGs in PARALLEL across two Metal contexts!
            let pbBox = UncheckedBox(value: pb)
            let (actionJpegOpt, encActionMs, watchJpegOpt, encWatchMs): (Data?, Double, Data?, Double) =
                await withCheckedContinuation { cont in
                    let group = DispatchGroup()
                    let box = OSAllocatedUnfairLock(initialState: (Data?.none, 0.0, Data?.none, 0.0))

                    group.enter()
                    encodeQueue.async { [actionEncoder] in
                        let tA = ContinuousClock.now
                        let d = actionEncoder.encodeJPEG(
                            pixelBuffer: pbBox.value,
                            targetWidth: actionSize.width,
                            targetHeight: actionSize.height,
                            quality: actionQuality
                        )
                        let ms = self.elapsedMs(since: tA)
                        box.withLock { $0.0 = d; $0.1 = ms }
                        group.leave()
                    }

                    if needSeparateWatch, let ws = watchSize {
                        group.enter()
                        encodeQueue.async { [watchEncoder] in
                            let tW = ContinuousClock.now
                            let d = watchEncoder.encodeJPEG(
                                pixelBuffer: pbBox.value,
                                targetWidth: ws.width,
                                targetHeight: ws.height,
                                quality: watchQuality
                            )
                            let ms = self.elapsedMs(since: tW)
                            box.withLock { $0.2 = d; $0.3 = ms }
                            group.leave()
                        }
                    }

                    group.notify(queue: encodeQueue) {
                        cont.resume(returning: box.withLock { $0 })
                    }
                }

            guard let actionJpeg = actionJpegOpt else {
                throw ScreenCaptureError.encodingFailed
            }

            let actionFrame = CapturedFrame(
                jpegData: actionJpeg,
                width: actionSize.width,
                height: actionSize.height,
                displayBounds: snapshot.1,
                fullDisplayBounds: snapshot.2,
                isFoveated: isFoveatedFrame,
                focusedAppName: isFoveatedFrame ? focusedAppName : "",
                capturedAt: snapshot.5,
                fingerprint: snapshot.6
            )

            var watchFrame: CapturedFrame? = nil
            if let ws = watchSize {
                if !needSeparateWatch {
                    watchFrame = actionFrame
                } else if let wJpeg = watchJpegOpt {
                    watchFrame = CapturedFrame(
                        jpegData: wJpeg,
                        width: ws.width,
                        height: ws.height,
                        displayBounds: snapshot.1,
                        fullDisplayBounds: snapshot.2,
                        isFoveated: isFoveatedFrame,
                        focusedAppName: isFoveatedFrame ? focusedAppName : "",
                        capturedAt: snapshot.5,
                        fingerprint: snapshot.6
                    )
                }
            }

            let timing = CaptureMicroTiming(
                usedContinuousStream: true,
                isFoveated: isFoveatedFrame,
                acquireMs: acquireMs,
                encodeActionMs: encActionMs,
                encodeWatchMs: encWatchMs,
                diffDelta: snapshot.7,
                actionBytes: actionJpeg.count,
                watchBytes: watchFrame?.jpegData.count ?? 0
            )
            return (actionFrame, watchFrame, timing)
        }

        // Fallback one-shot capture (CLI `watch`, first cold frame, static-window fovea reconfig, or display change).
        // Call ScreenCaptureKit directly instead of gating on CGPreflightScreenCaptureAccess(),
        // which can report stale false positives on newer macOS builds.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            let ns = error as NSError
            if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && ns.code == -3801 {
                throw ScreenCaptureError.permissionDenied
            }
            throw error
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        guard let display = selectActiveDisplay(from: content.displays, preferredID: currentDisplay) else {
            throw ScreenCaptureError.noDisplayFound
        }

        let fullBounds = display.frame
        let captureRect: CGRect
        let isFoveatedFrame: Bool
        if let f = focusRect {
            let clipped = f.intersection(fullBounds).integral
            if !clipped.isNull, clipped.width >= 200, clipped.height >= 140, !rectsClose(clipped, fullBounds, tol: 16) {
                captureRect = clipped
                isFoveatedFrame = true
            } else {
                captureRect = fullBounds
                isFoveatedFrame = false
            }
        } else {
            captureRect = fullBounds
            isFoveatedFrame = false
        }

        let shotScale: CGFloat = isFoveatedFrame ? 2.0 : 1.0
        let actionSize = CoordinateMapper.alignedCaptureSize(
            sourceWidth: Int((captureRect.width * shotScale).rounded()),
            sourceHeight: Int((captureRect.height * shotScale).rounded()),
            maxWidth: actionMaxWidth
        )
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cfg = SCStreamConfiguration()
        cfg.width = actionSize.width
        cfg.height = actionSize.height
        cfg.showsCursor = true
        cfg.capturesAudio = false
        cfg.scalesToFit = true
        cfg.preservesAspectRatio = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        if isFoveatedFrame {
            cfg.sourceRect = CGRect(
                x: captureRect.origin.x - fullBounds.origin.x,
                y: captureRect.origin.y - fullBounds.origin.y,
                width: captureRect.width,
                height: captureRect.height
            )
        }

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: cfg
        )
        let acquireMs = elapsedMs(since: t0)

        let tEncA = ContinuousClock.now
        guard let actionJpeg = actionEncoder.encodeJPEG(
            cgImage: cgImage,
            targetWidth: actionSize.width,
            targetHeight: actionSize.height,
            quality: actionQuality
        ) else {
            throw ScreenCaptureError.encodingFailed
        }
        let encActionMs = elapsedMs(since: tEncA)

        let now = Date()
        let actionFrame = CapturedFrame(
            jpegData: actionJpeg,
            width: actionSize.width,
            height: actionSize.height,
            displayBounds: captureRect,
            fullDisplayBounds: fullBounds,
            isFoveated: isFoveatedFrame,
            focusedAppName: isFoveatedFrame ? focusedAppName : "",
            capturedAt: now,
            fingerprint: UInt64(actionJpeg.count)
        )

        var watchFrame: CapturedFrame? = nil
        var encWatchMs = 0.0
        if watchMaxWidth > 0 {
            let watchSize = CoordinateMapper.alignedCaptureSize(
                sourceWidth: actionSize.width,
                sourceHeight: actionSize.height,
                maxWidth: watchMaxWidth
            )
            let tEncW = ContinuousClock.now
            if let wJpeg = watchEncoder.encodeJPEG(
                cgImage: cgImage,
                targetWidth: watchSize.width,
                targetHeight: watchSize.height,
                quality: watchQuality
            ) {
                encWatchMs = elapsedMs(since: tEncW)
                watchFrame = CapturedFrame(
                    jpegData: wJpeg,
                    width: watchSize.width,
                    height: watchSize.height,
                    displayBounds: captureRect,
                    fullDisplayBounds: fullBounds,
                    isFoveated: isFoveatedFrame,
                    focusedAppName: isFoveatedFrame ? focusedAppName : "",
                    capturedAt: now,
                    fingerprint: UInt64(wJpeg.count)
                )
            }
        }

        let timing = CaptureMicroTiming(
            usedContinuousStream: false,
            isFoveated: isFoveatedFrame,
            acquireMs: acquireMs,
            encodeActionMs: encActionMs,
            encodeWatchMs: encWatchMs,
            diffDelta: 0,
            actionBytes: actionJpeg.count,
            watchBytes: watchFrame?.jpegData.count ?? 0
        )
        return (actionFrame, watchFrame, timing)
    }

    private func cancelPendingWaiter(delta: Double) {
        let cont = waiterLock.withLock { wState -> CheckedContinuation<Double, Never>? in
            let c = wState.continuation
            wState.continuation = nil
            wState.baselineLuma = nil
            return c
        }
        cont?.resume(returning: delta)
    }

    private func rectsClose(_ a: CGRect, _ b: CGRect, tol: CGFloat) -> Bool {
        abs(a.origin.x - b.origin.x) <= tol
            && abs(a.origin.y - b.origin.y) <= tol
            && abs(a.width - b.width) <= tol
            && abs(a.height - b.height) <= tol
    }

    private func activeDisplayID(for focusRect: CGRect?) -> CGDirectDisplayID {
        if let f = focusRect {
            let center = CGPoint(x: f.midX, y: f.midY)
            var count: UInt32 = 0
            var did: CGDirectDisplayID = 0
            if CGGetDisplaysWithPoint(center, 1, &did, &count) == .success && count > 0 {
                return did
            }
        }
        return activeDisplayIDUnderCursor()
    }

    private func activeDisplayIDUnderCursor() -> CGDirectDisplayID {
        if let loc = CGEvent(source: nil)?.location {
            var count: UInt32 = 0
            var did: CGDirectDisplayID = 0
            if CGGetDisplaysWithPoint(loc, 1, &did, &count) == .success && count > 0 {
                return did
            }
        }
        return CGMainDisplayID()
    }

    private func selectActiveDisplay(from displays: [SCDisplay], preferredID: CGDirectDisplayID? = nil) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }
        let targetID = preferredID ?? activeDisplayIDUnderCursor()
        return displays.first(where: { $0.displayID == targetID })
            ?? displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? displays.first
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: ContinuousClock.now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}
