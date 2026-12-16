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
    public var acquireMs: Double
    public var encodeActionMs: Double
    public var encodeWatchMs: Double
    public var diffDelta: Double
    public var actionBytes: Int
    public var watchBytes: Int

    public init(
        usedContinuousStream: Bool = false,
        acquireMs: Double = 0,
        encodeActionMs: Double = 0,
        encodeWatchMs: Double = 0,
        diffDelta: Double = 0,
        actionBytes: Int = 0,
        watchBytes: Int = 0
    ) {
        self.usedContinuousStream = usedContinuousStream
        self.acquireMs = acquireMs
        self.encodeActionMs = encodeActionMs
        self.encodeWatchMs = encodeWatchMs
        self.diffDelta = diffDelta
        self.actionBytes = actionBytes
        self.watchBytes = watchBytes
    }
}

/// Captures the active macOS display into 32-pixel-aligned JPEG frame(s) ready for Q435B + SparkScore.
public protocol ScreenCapturer: Sendable {
    func startStreamIfSupported(maxWidth: Int) async
    func stopStream() async
    func currentFrameSequence() -> UInt64
    /// Waits for a visible screen update after an action (event-driven settle instead of blind sleep).
    func waitForVisualChange(afterSequence: UInt64, minDelta: Double, settleMs: Int, timeoutMs: Int) async -> Double
    func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame
    func captureDualScale(
        actionMaxWidth: Int,
        actionQuality: Double,
        watchMaxWidth: Int,
        watchQuality: Double
    ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming)
}

public extension ScreenCapturer {
    func startStreamIfSupported(maxWidth: Int) async {}
    func stopStream() async {}
    func currentFrameSequence() -> UInt64 { 0 }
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
        var displayBounds: CGRect = .zero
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
            // 420f NV12 uses 2.67x less memory bandwidth than 32BGRA, gives direct Y plane for
            // LumaGrid diffing, and matches AppleJPEG's native 4:2:0 YCbCr hardware input!
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

            let newStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
            try await newStream.startCapture()

            self.stream = newStream
            self.streamWidth = maxWidth
            self.streamDisplayID = display.displayID
            stateLock.withLock { slot in
                slot.displayBounds = display.frame
                slot.activeDisplayID = display.displayID
            }
        } catch {
            self.stream = nil
        }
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
        let t0 = ContinuousClock.now

        // Fast path: grab the latest IOSurface CVPixelBuffer straight from our hot SCStream!
        let snapshot = stateLock.withLock { slot -> (UncheckedBox<CVPixelBuffer>?, CGRect, Int, Int, Date, UInt64, Double, CGDirectDisplayID) in
            (slot.buffer, slot.displayBounds, slot.width, slot.height, slot.capturedAt,
             slot.luma?.fingerprint ?? 0, slot.deltaFromPrev, slot.activeDisplayID)
        }

        let currentDisplay = activeDisplayIDUnderCursor()
        if let pb = snapshot.0?.value,
           snapshot.7 == currentDisplay,
           Date().timeIntervalSince(snapshot.4) < 0.75,
           snapshot.2 >= min(actionMaxWidth, 640) {
            let acquireMs = elapsedMs(since: t0)
            let actionSize = CoordinateMapper.alignedCaptureSize(
                sourceWidth: Int(snapshot.1.width > 0 ? snapshot.1.width : CGFloat(snapshot.2)),
                sourceHeight: Int(snapshot.1.height > 0 ? snapshot.1.height : CGFloat(snapshot.3)),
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

            // Encode action (1024px) and watch (640px) JPEGs in PARALLEL across two Metal contexts!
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
                capturedAt: snapshot.4,
                fingerprint: snapshot.5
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
                        capturedAt: snapshot.4,
                        fingerprint: snapshot.5
                    )
                }
            }

            let timing = CaptureMicroTiming(
                usedContinuousStream: true,
                acquireMs: acquireMs,
                encodeActionMs: encActionMs,
                encodeWatchMs: encWatchMs,
                diffDelta: snapshot.6,
                actionBytes: actionJpeg.count,
                watchBytes: watchFrame?.jpegData.count ?? 0
            )
            return (actionFrame, watchFrame, timing)
        }

        // Fallback one-shot capture (CLI `watch`, first cold frame, or display change).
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
        guard let display = selectActiveDisplay(from: content.displays) else {
            throw ScreenCaptureError.noDisplayFound
        }

        let displayBounds = display.frame
        let actionSize = CoordinateMapper.alignedCaptureSize(
            sourceWidth: display.width,
            sourceHeight: display.height,
            maxWidth: actionMaxWidth
        )
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cfg = SCStreamConfiguration()
        cfg.width = actionSize.width
        cfg.height = actionSize.height
        cfg.showsCursor = true
        cfg.capturesAudio = false
        cfg.scalesToFit = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA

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
            displayBounds: displayBounds,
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
                    displayBounds: displayBounds,
                    capturedAt: now,
                    fingerprint: UInt64(wJpeg.count)
                )
            }
        }

        let timing = CaptureMicroTiming(
            usedContinuousStream: false,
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

    private func selectActiveDisplay(from displays: [SCDisplay]) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }
        let targetID = activeDisplayIDUnderCursor()
        return displays.first(where: { $0.displayID == targetID })
            ?? displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? displays.first
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: ContinuousClock.now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}
