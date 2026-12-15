// SPDX-License-Identifier: Apache-2.0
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
        case "-h", "--help", "help":
            printUsage()
        default:
            fputs("Unknown command: \(subcmd)\n\n", stderr)
            printUsage()
            exit(1)
        }
    }

    private static func cmdCheck(config: TripleLindyConfig) async {
        let client = GlitterClient(config: config)
        print("TripleLindy check")
        print("  Glitter Q435B URL:      \(config.effectiveQ435bURL.absoluteString)")
        print("  Glitter SparkScore URL: \(config.effectiveSparkscoreURL.absoluteString)")
        do {
            let caps = try await client.checkHealth()
            print("  Glitter health:         OK")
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
        let client = GlitterClient(config: config)
        do {
            let t = try await client.warmQ435b(
                messages: SystemPrompts.warmMessages(),
                tools: SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: 0
            )
            print(String(
                format: "Warmed Q435B Bank 0 (Slot 0) in %.1f ms (prompt=%d tok, cached=%d tok, prefill=%.1f ms)",
                t.wallMs, t.promptTokens, t.cachedTokens, t.prefillMs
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

    private static func printUsage() {
        print("""
        triplelindy — open-source real-time macOS computer use on Glitter (sparkscore + q435b)

        Usage:
          triplelindy check [--url URL] [--sparkscore-url URL]
          triplelindy warm  [--url URL]
          triplelindy watch --goal "<goal>" [--url URL]
          triplelindy run   "<goal>" [options]
          triplelindy permissions [--request]

        Options:
          --url URL              Glitter unified URL (default: $TRIPLELINDY_GLITTER_URL or http://127.0.0.1:8791)
          --q435b-url URL        Override Q435B (/v1/chat/completions) endpoint
          --sparkscore-url URL   Override SparkScore (/v1/systemone) endpoint
          --mode MODE            turbo | balanced | careful (default: turbo)
          --max-steps N          Maximum action steps (default: 24)
          --width PX             Max capture width, 32-aligned for ViT (default: 1280)
          --dry-run              Plan, watch, and gate without injecting real mouse/keyboard input
          --no-safety            Disable SparkScore pre-action safety gate
          --no-watch             Disable SparkScore vision watch between turns
          --no-takeover          Disable physical mouse/Esc takeover monitor
          --auto-confirm         Automatically approve SparkScore confirmation prompts (CI/demos only)
        """)
    }
}
