// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import CoreVideo
import Foundation
import TripleLindyCore

@main
struct TripleLindyCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcmd = args.first else {
            printUsage()
            exit(0)
        }

        let rest = Array(args.dropFirst())
        var config = TripleLindyConfig.fromEnvironment()
        var positional: [String] = []
        var autoConfirm = false
        var requestPerms = false
        var goalFlag: String?

        var i = 0
        while i < rest.count {
            let a = rest[i]
            switch a {
            case "--url", "--glitter-url":
                i += 1
                if i < rest.count, let u = URL(string: rest[i]), u.scheme != nil { config.glitterURL = u }
            case "--hub-url":
                i += 1
                if i < rest.count, let u = URL(string: rest[i]), u.scheme != nil { config.hubURLOverride = u }
            case "--q435b-url":
                i += 1
                if i < rest.count, let u = URL(string: rest[i]), u.scheme != nil { config.q435bURLOverride = u }
            case "--sparkscore-url":
                i += 1
                if i < rest.count, let u = URL(string: rest[i]), u.scheme != nil { config.sparkscoreURLOverride = u }
            case "--mode":
                i += 1
                if i < rest.count, let m = DiveSpeedMode(rawValue: rest[i].lowercased()) { config.speedMode = m }
            case "--max-steps":
                i += 1
                if i < rest.count, let n = Int(rest[i]), n > 0 { config.maxSteps = n }
            case "--width":
                i += 1
                if i < rest.count, let w = Int(rest[i]), w >= 640 { config.maxCaptureWidth = w }
            case "--goal":
                i += 1
                if i < rest.count { goalFlag = rest[i] }
            case "--dry-run":
                config.dryRun = true
            case "--no-safety":
                config.enableSafetyGate = false
            case "--no-watch":
                config.enableVisionWatch = false
            case "--no-takeover":
                config.enableHumanTakeover = false
            case "--auto-confirm":
                autoConfirm = true
            case "--request":
                requestPerms = true
            case "-h", "--help":
                printUsage()
                exit(0)
            default:
                positional.append(a)
            }
            i += 1
        }

        switch subcmd {
        case "check":
            await cmdCheck(config: config)
        case "warm":
            await cmdWarm(config: config)
        case "watch":
            let goal = goalFlag ?? positional.joined(separator: " ")
            await cmdWatch(config: config, goal: goal.isEmpty ? "Inspect current screen" : goal)
        case "run":
            let goal = goalFlag ?? positional.joined(separator: " ")
            guard !goal.isEmpty else {
                fputs("Error: `triplelindy run` requires a goal string.\n", stderr)
                exit(1)
            }
            await cmdRun(config: config, goal: goal, autoConfirm: autoConfirm)
        case "permissions":
            await cmdPermissions(request: requestPerms)
        case "bench-mac":
            await cmdBenchMac(config: config)
        case "-h", "--help", "help":
            printUsage()
        default:
            fputs("Unknown command: \(subcmd)\n\n", stderr)
            printUsage()
            exit(1)
        }
    }

    private static func cmdCheck(config: TripleLindyConfig) async {
        let client: any GlitterBackend = TripleLindyEngine.makeDefaultBackend(config: config)
        print("TripleLindy check")
        if let hubURL = config.effectiveHubURL {
            print("  Binary Hub WS URL:      \(hubURL.absoluteString)")
        } else {
            print("  Glitter Q435B URL:      \(config.effectiveQ435bURL.absoluteString)")
            print("  Glitter SparkScore URL: \(config.effectiveSparkscoreURL.absoluteString)")
        }
        do {
            let caps = try await client.checkHealth()
            print("  Glitter health:         OK")
            if let hub = client as? any FastHubBackend {
                print("  Hub KV Bank lease:      primary=B\(hub.assignedPrimaryBank), escalation=\(hub.assignedEscalationBank.map { "B\($0)" } ?? "none"), clients=\(hub.activeHubClients)/\(hub.maxHubClients)")
            }
            if !caps.device.isEmpty { print("  Device:                 \(caps.device)") }
            print("  q435b (sparkqwen):      \(caps.llm ? "LOADED" : "MISSING")")
            print("  sparkscore (d3-ultra):  \(caps.scorer ? "LOADED" : "MISSING")")
            print("  Optional STT/TTS:       stt=\(caps.stt ? "yes" : "macOS native"), tts=\(caps.tts ? "yes" : "macOS native")")
            if let arena = caps.weightArenaGiB {
                print(String(format: "  WeightArena:            %.2f GiB", arena))
            }
            if let avail = caps.memAvailGiB {
                print(String(format: "  Host MemAvail:          %.2f GiB", avail))
            }
            if !caps.loadedSparkles.isEmpty {
                print("  Loaded Sparkles:        \(caps.loadedSparkles.joined(separator: ", "))")
            }
        } catch {
            print("  Glitter health:         UNREACHABLE (\(error.localizedDescription))")
        }

        let perms = MacPermissions.currentStatus()
        print("  macOS Screen Recording: \(perms.screenRecording ? "GRANTED" : "MISSING")")
        print("  macOS Accessibility:    \(perms.accessibility ? "GRANTED" : "MISSING")")
        print("  macOS Microphone:       \(perms.microphone ? "GRANTED" : "NOT GRANTED")")
        print("  macOS Speech Recog:     \(perms.speechRecognition ? "GRANTED" : "NOT GRANTED")")
    }

    private static func cmdWarm(config: TripleLindyConfig) async {
        let client: any GlitterBackend = TripleLindyEngine.makeDefaultBackend(config: config)
        do {
            _ = try? await client.checkHealth()
            let bank = (client as? any FastHubBackend)?.assignedPrimaryBank ?? 0
            let warmCompact = config.useCompactReflexProtocol && config.speedMode != .careful
            let t = try await client.warmQ435b(
                messages: SystemPrompts.warmMessages(compact: warmCompact),
                tools: warmCompact ? [] : SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: bank
            )
            print(String(
                format: "Warmed Q435B Bank %d (Slot 0) in %.1f ms (prompt=%d tok, cached=%d tok, prefill=%.1f ms)",
                t.kvBank, t.wallMs, t.promptTokens, t.cachedTokens, t.prefillMs
            ))
        } catch {
            fputs("Warm failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func cmdWatch(config: TripleLindyConfig, goal: String) async {
        let capturer = MacScreenCapture()
        let inspector = MacAccessibilityInspector()
        let client = GlitterClient(config: config)
        do {
            let frame = try await capturer.captureActiveDisplay(
                maxWidth: config.maxCaptureWidth,
                jpegQuality: config.jpegQuality
            )
            let ctx = await inspector.inspect(displayBounds: frame.displayBounds)
            let watch = SystemPrompts.screenWatchPayload(goal: goal, lastAction: nil, desktopContext: ctx)
            let resp = try await client.scoreSystemOne(
                state: watch.state,
                knowledge: nil,
                images: [frame.dataURL],
                remember: false,
                priority: nil,
                questions: watch.questions
            )
            print("SparkScore live vision check (\(frame.width)x\(frame.height), app=\(ctx.frontmostApp)):")
            print(String(format: "  goal_achieved:      %.3f", resp.noul("goal_achieved")))
            print(String(format: "  action_took_effect: %.3f", resp.noul("action_took_effect")))
            print("  screen_blocker:     \(resp.choice("screen_blocker"))")
            print("  next_route:         \(resp.choice("next_route"))")
            print(String(
                format: "  latency:            engine=%.1f ms, wall=%.1f ms (prefix=%d tok)",
                resp.timing.engineMs, resp.timing.wallMs, resp.timing.prefixTokens
            ))
        } catch {
            fputs("Watch failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func cmdRun(config: TripleLindyConfig, goal: String, autoConfirm: Bool) async {
        let confirmHandler: ConfirmationHandler = { prompt in
            if autoConfirm {
                print("  [auto-confirm] Allowing: \(prompt.action.shortDescription)")
                return true
            }
            print("\n[SparkScore Safety Gate] \(prompt.reason)")
            print("  Proposed action: \(prompt.action.shortDescription)")
            print("  Allow? [y/N]: ", terminator: "")
            fflush(stdout)
            let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return line == "y" || line == "yes"
        }

        let outcome = await MainActor.run { () -> Task<DiveRunOutcome, Never> in
            let engine = TripleLindyEngine(
                config: config,
                enableTakeoverMonitor: config.enableHumanTakeover && !config.dryRun,
                externalConfirmationHandler: confirmHandler
            )
            return Task { @MainActor in
                await engine.runGoalAndWait(goal)
            }
        }.value

        print("\nTripleLindy run summary — goal: \"\(outcome.goal)\"")
        for entry in outcome.trace {
            var metrics: [String] = ["B\(entry.bankUsed):\(entry.effortUsed)"]
            if let q = entry.q435bTiming, q.tokPerSec > 0 {
                metrics.append(String(format: "q435b=%.1f tok/s (kv=%.0f%%)", q.tokPerSec, q.cacheHitPercent))
            }
            if let s = entry.sparkScoreTiming, s.engineMs > 0 || s.wallMs > 0 {
                metrics.append(String(format: "sparkscore=%.0fms", s.engineMs > 0 ? s.engineMs : s.wallMs))
            }
            if let risk = entry.safetyRisk {
                metrics.append("risk=\(risk)")
            }
            print("  step \(entry.step) [\(metrics.joined(separator: ", "))] \(entry.actionDescription) -> \(entry.note)")
        }
        print("Result: \(outcome.finalPhase.statusLabel)")

        if case .failed = outcome.finalPhase {
            exit(1)
        }
    }

    private static func cmdPermissions(request: Bool) async {
        if request {
            MacPermissions.requestScreenRecording()
            MacPermissions.requestAccessibilityPrompt()
            _ = await MacPermissions.requestVoicePermissions()
        }
        let perms = MacPermissions.currentStatus()
        print("Screen Recording:   \(perms.screenRecording ? "GRANTED" : "MISSING")")
        print("Accessibility:      \(perms.accessibility ? "GRANTED" : "MISSING")")
        print("Microphone:         \(perms.microphone ? "GRANTED" : "NOT GRANTED")")
        print("Speech Recognition: \(perms.speechRecognition ? "GRANTED" : "NOT GRANTED")")
    }

    private static func cmdBenchMac(config: TripleLindyConfig) async {
        print("TripleLindy Mac bridge micro-benchmark (realistic UI texture)")
        let actionEnc = MetalFrameEncoder()
        let watchEnc = MetalFrameEncoder()
        let encodeQ = DispatchQueue(label: "triplelindy.bench.encode", qos: .userInteractive, attributes: .concurrent)

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]

        // 1. Realistic high-entropy 1280x800 420f NV12 (actual SCStream native format)
        var nv12Opt: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1280, 800, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &nv12Opt)
        if let pb = nv12Opt {
            CVPixelBufferLockBaseAddress(pb, [])
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
                let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                for y in 0..<800 {
                    let row = yBase.advanced(by: y * bpr)
                    let band = (y / 24) & 1
                    for x in 0..<1280 {
                        // Simulate dense desktop text + UI chrome edges for realistic JPEG entropy
                        let glyph = ((x ^ (y &* 3)) & 7) == 0 ? 220 : (band == 0 ? 32 : 242)
                        row[x] = UInt8(truncatingIfNeeded: glyph &+ ((x &* 13 &+ y &* 7) & 15))
                    }
                }
            }
            if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
                let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                for y in 0..<400 {
                    let row = uvBase.advanced(by: y * bpr)
                    for x in 0..<1280 {
                        row[x] = UInt8(truncatingIfNeeded: 112 &+ ((x &+ y) & 31))
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            // Warm both Metal contexts once
            _ = actionEnc.encodeJPEG(pixelBuffer: pb, targetWidth: 1024, targetHeight: 640, quality: config.jpegQuality)
            _ = watchEnc.encodeJPEG(pixelBuffer: pb, targetWidth: 640, targetHeight: 416, quality: config.watchJpegQuality)

            let iters = 25
            var diffMs: [Double] = []
            var enc1024Ms: [Double] = []
            var enc640Ms: [Double] = []
            var dualParMs: [Double] = []
            var bytes1024 = 0
            var bytes640 = 0

            for _ in 0..<iters {
                let t0 = ContinuousClock.now
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                    _ = LumaGrid.fromNV12Plane0(
                        baseAddress: yBase,
                        width: 1280,
                        height: 800,
                        bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                    )
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                let d0 = t0.duration(to: ContinuousClock.now)
                diffMs.append(Double(d0.components.seconds) * 1000.0 + Double(d0.components.attoseconds) / 1e15)

                let t1 = ContinuousClock.now
                if let j1 = actionEnc.encodeJPEG(pixelBuffer: pb, targetWidth: 1024, targetHeight: 640, quality: config.jpegQuality) {
                    bytes1024 = j1.count
                }
                let d1 = t1.duration(to: ContinuousClock.now)
                enc1024Ms.append(Double(d1.components.seconds) * 1000.0 + Double(d1.components.attoseconds) / 1e15)

                let t2 = ContinuousClock.now
                if let j2 = watchEnc.encodeJPEG(pixelBuffer: pb, targetWidth: 640, targetHeight: 416, quality: config.watchJpegQuality) {
                    bytes640 = j2.count
                }
                let d2 = t2.duration(to: ContinuousClock.now)
                enc640Ms.append(Double(d2.components.seconds) * 1000.0 + Double(d2.components.attoseconds) / 1e15)

                let tPar = ContinuousClock.now
                struct PBBox: @unchecked Sendable { let value: CVPixelBuffer }
                let pbBox = PBBox(value: pb)
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let grp = DispatchGroup()
                    grp.enter()
                    encodeQ.async {
                        _ = actionEnc.encodeJPEG(pixelBuffer: pbBox.value, targetWidth: 1024, targetHeight: 640, quality: config.jpegQuality)
                        grp.leave()
                    }
                    grp.enter()
                    encodeQ.async {
                        _ = watchEnc.encodeJPEG(pixelBuffer: pbBox.value, targetWidth: 640, targetHeight: 416, quality: config.watchJpegQuality)
                        grp.leave()
                    }
                    grp.notify(queue: encodeQ) {
                        cont.resume()
                    }
                }
                let dPar = tPar.duration(to: ContinuousClock.now)
                dualParMs.append(Double(dPar.components.seconds) * 1000.0 + Double(dPar.components.attoseconds) / 1e15)
            }

            let median: ([Double]) -> Double = { arr in
                let s = arr.sorted()
                return s[s.count / 2]
            }
            print(String(format: "  LumaGrid 32x18 NV12 (1280x800):     p50=%.4f ms", median(diffMs)))
            print(String(format: "  Metal JPEG 1024x640 NV12 (q435b):   p50=%.2f ms (%d bytes)", median(enc1024Ms), bytes1024))
            print(String(format: "  Metal JPEG 640x416  NV12 (watch):   p50=%.2f ms (%d bytes)", median(enc640Ms), bytes640))
            print(String(format: "  Dual-scale PARALLEL (1024 + 640):   p50=%.2f ms (vs %.2f ms seq)", median(dualParMs), median(enc1024Ms) + median(enc640Ms)))
        }

        // 2. Live SCStream capture if Screen Recording permission is granted
        let perms = MacPermissions.currentStatus()
        if perms.screenRecording {
            let cap = MacScreenCapture()
            await cap.startStreamIfSupported(maxWidth: config.maxCaptureWidth)
            try? await Task.sleep(nanoseconds: 250_000_000)
            var acqMs: [Double] = []
            var encMs: [Double] = []
            for _ in 0..<10 {
                if let res = try? await cap.captureDualScale(
                    actionMaxWidth: config.maxCaptureWidth,
                    actionQuality: config.jpegQuality,
                    watchMaxWidth: config.watchCaptureWidth,
                    watchQuality: config.watchJpegQuality
                ) {
                    acqMs.append(res.timing.acquireMs)
                    encMs.append(res.timing.encodeActionMs + res.timing.encodeWatchMs)
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            await cap.stopStream()
            if !acqMs.isEmpty {
                let sA = acqMs.sorted(), sE = encMs.sorted()
                print(String(format: "  Live SCStream capture acquire:      p50=%.2f ms", sA[sA.count / 2]))
                print(String(format: "  Live SCStream dual-scale encode:    p50=%.2f ms", sE[sE.count / 2]))
            }
        } else {
            print("  Live SCStream capture:              skipped (Screen Recording not granted)")
        }

        // 3. Batched AX inspection benchmark
        let inspector = MacAccessibilityInspector()
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        var axMs: [Double] = []
        var elCount = 0
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            let ctx = await inspector.inspect(displayBounds: bounds)
            let d = t0.duration(to: ContinuousClock.now)
            axMs.append(Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15)
            elCount = ctx.elements.count
        }
        let sAx = axMs.sorted()
        print(String(format: "  Batched AX inspection (%2d elems):  p50=%.2f ms (trusted=%@)", elCount, sAx[sAx.count / 2], perms.accessibility ? "yes" : "no"))
    }

    private static func printUsage() {
        print("""
        triplelindy — open-source real-time macOS computer use on Glitter (sparkscore + q435b)

        Usage:
          triplelindy check [--url URL] [--hub-url WS_URL] [--sparkscore-url URL]
          triplelindy warm  [--url URL] [--hub-url WS_URL]
          triplelindy watch --goal "<goal>" [--url URL]
          triplelindy run   "<goal>" [options]
          triplelindy bench-mac
          triplelindy permissions [--request]

        Options:
          --url URL              Glitter URL or Hub WS URL (default: $TRIPLELINDY_GLITTER_URL or http://127.0.0.1:8791)
          --hub-url WS_URL       Co-located GB10 binary WebSocket Hub (e.g. ws://spark:8792/ws/dive)
          --q435b-url URL        Override Q435B (/v1/chat/completions) endpoint
          --sparkscore-url URL   Override SparkScore (/v1/systemone) endpoint
          --mode MODE            turbo | balanced | careful (default: turbo)
          --max-steps N          Maximum action steps (default: 24)
          --width PX             Max Q435B capture width, 32-aligned for ViT (default: 1024)
          --dry-run              Plan, watch, and gate without injecting real mouse/keyboard input
          --no-safety            Disable SparkScore pre-action safety gate
          --no-watch             Disable SparkScore vision watch between turns
          --no-takeover          Disable physical mouse/Esc takeover monitor
          --auto-confirm         Automatically approve SparkScore confirmation prompts (CI/demos only)
        """)
    }
}
