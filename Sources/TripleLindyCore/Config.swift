// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import Foundation

/// High-speed configuration for TripleLindy's dual-Sparkle (`sparkscore` + `q435b`) loop,
/// Mac capture bridge, and optional persistent binary Hub (`ws://<spark>:8792/ws/dive`).
public enum DiveSpeedMode: String, Codable, CaseIterable, Sendable {
    /// Reflex-first: Step 1 goes straight to Q435B Bank 0 (`reasoning_effort="off"`) at 1024px,
    /// SparkScore watches 640px frames on subsequent steps and escalates tricky screens to Bank 1
    /// (`reasoning_effort="low"` at 1280px). Fastest Skydive-class response.
    case turbo
    /// Balanced: Bank 0 `reasoning_effort="off"` for direct UI steps, SparkScore vision watch on
    /// every step, lower threshold for Bank 1 `reasoning_effort="low"` escalation.
    case balanced
    /// Careful: Q435B runs Bank 1 (`reasoning_effort="low"` at 1280px) on every step and SparkScore
    /// gates actions with a stricter confirmation threshold.
    case careful

    public var label: String {
        switch self {
        case .turbo: return "Turbo"
        case .balanced: return "Balanced"
        case .careful: return "Careful"
        }
    }
}

public struct TripleLindyConfig: Codable, Equatable, Sendable {
    /// Unified Glitter URL (`http://<spark>:8791`) OR TripleLindy binary WebSocket Hub URL
    /// (`ws://<spark>:8792/ws/dive` or `http://<spark>:8792`).
    public var glitterURL: URL
    public var q435bURLOverride: URL?
    public var sparkscoreURLOverride: URL?
    /// Optional explicit binary Hub WebSocket URL (`ws://<spark>:8792/ws/dive`).
    public var hubURLOverride: URL?
    public var apiKey: String?

    public var q435bModel: String
    public var sparkscoreModel: String

    public var speedMode: DiveSpeedMode
    public var maxSteps: Int
    /// Primary Q435B reflex capture width (32-aligned; 1024px = ~640 ViT tokens for fast prefill).
    public var maxCaptureWidth: Int
    /// Higher-detail capture width used when escalating to Bank 1 careful mode (32-aligned).
    public var carefulCaptureWidth: Int
    /// Compact capture width for SparkScore System-1 vision watch (512px = 160 ViT tokens, ~142 ms N1X/GB10).
    public var watchCaptureWidth: Int
    public var jpegQuality: Double
    public var watchJpegQuality: Double
    /// When true, Bank 0 reflex mode emits ultra-compact 1-line actions (`click(x,y)`, `key("cmd+l")`,
    /// ~5–10 tokens, 22–61 ms decode) instead of verbose 39–56 token XML tool calls (~400–573 ms decode).
    public var useCompactReflexProtocol: Bool

    /// When true, actions are logged and annotated on screen without firing real clicks/keys.
    public var dryRun: Bool
    /// When true, SparkScore gates commit/state-changing actions before execution.
    public var enableSafetyGate: Bool
    /// When true, SparkScore checks post-action frames for goal completion & blockers.
    public var enableVisionWatch: Bool
    /// When true, allows SparkScore to terminate the loop immediately on high `goal_achieved`
    /// without a final Q435B check. Defaults to `false` so Q435B always verifies at full resolution
    /// and reports concrete answers (e.g. prices/status) in `done(text)`.
    public var allowSparkScoreAutoComplete: Bool
    /// When true, runs one resident SparkScore visual check (~140 ms) on Q435B's proposed `done()`
    /// answer for lookup/price/status goals to catch hallucinations before displaying to the user.
    public var enableDoneVerification: Bool
    /// When true, checks live frontmost window & SCStream luma drift (~0.05 ms) right before
    /// firing coordinate-sensitive clicks/drags, aborting stale actions if focus shifted mid-step.
    public var enableFreshnessGuard: Bool
    /// When true, probes local Chromium CDP (`127.0.0.1:<cdpPort>`) in <5 ms (0 ms cached miss)
    /// for exact active tab URL, visible text, and DOM elements without Python/Playwright bloat.
    public var enableCDPBridge: Bool
    /// Localhost port for optional direct Chrome DevTools Protocol (default 9222).
    public var cdpPort: Int
    /// When true, live speech partials can trigger an early first step while the user keeps talking.
    public var enableEarlyStart: Bool
    /// When true, physical mouse movement (> threshold), click, or Escape immediately cancels the run.
    public var enableHumanTakeover: Bool
    /// When true, keeps a continuous ScreenCaptureKit SCStream hot during sessions for <5 ms capture
    /// and event-driven UI settle detection instead of fixed post-action sleeps.
    public var enableContinuousCapture: Bool
    /// When true, dynamically focuses ScreenCaptureKit (`SCStreamConfiguration.sourceRect`) around the
    /// active frontmost window on wide/ultrawide displays for 3–4× sharper text and fewer ViT tokens,
    /// zooming back out to full display automatically on `overview()` or retries.
    public var enableFoveatedCapture: Bool
    /// 32-aligned capture width when foveated onto an active window (896px ≈ 530 ViT tokens).
    public var foveaCaptureWidth: Int
    /// When true, short status phrases are spoken back.
    public var speakFeedback: Bool
    /// Probability threshold for SparkScore `needs_confirm` to pause and prompt the user.
    public var confirmThreshold: Double
    /// Probability threshold for SparkScore `goal_achieved` to conclude immediately.
    public var goalDoneThreshold: Double
    /// Optional custom safety policy appended to the SparkScore Knowledge Pack.
    public var customSafetyPolicy: String
    /// Minimum physical mouse travel in points to trigger human takeover.
    public var takeoverMouseThresholdPx: Double
    /// Stable client identifier sent to `triplelindy-hub` for persistent KV-bank affinity.
    public var clientId: String

    public init(
        glitterURL: URL = URL(string: "http://127.0.0.1:8791")!,
        q435bURLOverride: URL? = nil,
        sparkscoreURLOverride: URL? = nil,
        hubURLOverride: URL? = nil,
        apiKey: String? = nil,
        q435bModel: String = "qwen4-35b-a3b",
        sparkscoreModel: String = "sparkscore-d3",
        speedMode: DiveSpeedMode = .turbo,
        maxSteps: Int = 24,
        maxCaptureWidth: Int = 1024,
        carefulCaptureWidth: Int = 1280,
        watchCaptureWidth: Int = 512,
        jpegQuality: Double = 0.72,
        watchJpegQuality: Double = 0.65,
        useCompactReflexProtocol: Bool = false,
        dryRun: Bool = false,
        enableSafetyGate: Bool = true,
        enableVisionWatch: Bool = true,
        allowSparkScoreAutoComplete: Bool = false,
        enableDoneVerification: Bool = true,
        enableFreshnessGuard: Bool = true,
        enableCDPBridge: Bool = true,
        cdpPort: Int = 9222,
        enableEarlyStart: Bool = true,
        enableHumanTakeover: Bool = true,
        enableContinuousCapture: Bool = true,
        enableFoveatedCapture: Bool = true,
        foveaCaptureWidth: Int = 896,
        speakFeedback: Bool = false,
        confirmThreshold: Double = 0.55,
        goalDoneThreshold: Double = 0.94,
        customSafetyPolicy: String = "",
        takeoverMouseThresholdPx: Double = 180.0,
        clientId: String = Host.current().localizedName ?? "mac-client"
    ) {
        self.glitterURL = glitterURL
        self.q435bURLOverride = q435bURLOverride
        self.sparkscoreURLOverride = sparkscoreURLOverride
        self.hubURLOverride = hubURLOverride
        self.apiKey = apiKey
        self.q435bModel = q435bModel
        self.sparkscoreModel = sparkscoreModel
        self.speedMode = speedMode
        self.maxSteps = maxSteps
        self.maxCaptureWidth = maxCaptureWidth
        self.carefulCaptureWidth = carefulCaptureWidth
        self.watchCaptureWidth = watchCaptureWidth
        self.jpegQuality = jpegQuality
        self.watchJpegQuality = watchJpegQuality
        self.useCompactReflexProtocol = useCompactReflexProtocol
        self.dryRun = dryRun
        self.enableSafetyGate = enableSafetyGate
        self.enableVisionWatch = enableVisionWatch
        self.allowSparkScoreAutoComplete = allowSparkScoreAutoComplete
        self.enableDoneVerification = enableDoneVerification
        self.enableFreshnessGuard = enableFreshnessGuard
        self.enableCDPBridge = enableCDPBridge
        self.cdpPort = cdpPort
        self.enableEarlyStart = enableEarlyStart
        self.enableHumanTakeover = enableHumanTakeover
        self.enableContinuousCapture = enableContinuousCapture
        self.enableFoveatedCapture = enableFoveatedCapture
        self.foveaCaptureWidth = foveaCaptureWidth
        self.speakFeedback = speakFeedback
        self.confirmThreshold = confirmThreshold
        self.goalDoneThreshold = goalDoneThreshold
        self.customSafetyPolicy = customSafetyPolicy
        self.takeoverMouseThresholdPx = takeoverMouseThresholdPx
        self.clientId = clientId
    }

    public init(from decoder: Decoder) throws {
        let d = TripleLindyConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.glitterURL = try c.decodeIfPresent(URL.self, forKey: .glitterURL) ?? d.glitterURL
        self.q435bURLOverride = try c.decodeIfPresent(URL.self, forKey: .q435bURLOverride)
        self.sparkscoreURLOverride = try c.decodeIfPresent(URL.self, forKey: .sparkscoreURLOverride)
        self.hubURLOverride = try c.decodeIfPresent(URL.self, forKey: .hubURLOverride)
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey)
        self.q435bModel = try c.decodeIfPresent(String.self, forKey: .q435bModel) ?? d.q435bModel
        self.sparkscoreModel = try c.decodeIfPresent(String.self, forKey: .sparkscoreModel) ?? d.sparkscoreModel
        self.speedMode = try c.decodeIfPresent(DiveSpeedMode.self, forKey: .speedMode) ?? d.speedMode
        self.maxSteps = try c.decodeIfPresent(Int.self, forKey: .maxSteps) ?? d.maxSteps
        self.maxCaptureWidth = try c.decodeIfPresent(Int.self, forKey: .maxCaptureWidth) ?? d.maxCaptureWidth
        self.carefulCaptureWidth = try c.decodeIfPresent(Int.self, forKey: .carefulCaptureWidth) ?? d.carefulCaptureWidth
        self.watchCaptureWidth = try c.decodeIfPresent(Int.self, forKey: .watchCaptureWidth) ?? d.watchCaptureWidth
        self.jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? d.jpegQuality
        self.watchJpegQuality = try c.decodeIfPresent(Double.self, forKey: .watchJpegQuality) ?? d.watchJpegQuality
        self.useCompactReflexProtocol = try c.decodeIfPresent(Bool.self, forKey: .useCompactReflexProtocol) ?? d.useCompactReflexProtocol
        self.dryRun = try c.decodeIfPresent(Bool.self, forKey: .dryRun) ?? d.dryRun
        self.enableSafetyGate = try c.decodeIfPresent(Bool.self, forKey: .enableSafetyGate) ?? d.enableSafetyGate
        self.enableVisionWatch = try c.decodeIfPresent(Bool.self, forKey: .enableVisionWatch) ?? d.enableVisionWatch
        self.allowSparkScoreAutoComplete = try c.decodeIfPresent(Bool.self, forKey: .allowSparkScoreAutoComplete) ?? d.allowSparkScoreAutoComplete
        self.enableDoneVerification = try c.decodeIfPresent(Bool.self, forKey: .enableDoneVerification) ?? d.enableDoneVerification
        self.enableFreshnessGuard = try c.decodeIfPresent(Bool.self, forKey: .enableFreshnessGuard) ?? d.enableFreshnessGuard
        self.enableCDPBridge = try c.decodeIfPresent(Bool.self, forKey: .enableCDPBridge) ?? d.enableCDPBridge
        self.cdpPort = try c.decodeIfPresent(Int.self, forKey: .cdpPort) ?? d.cdpPort
        self.enableEarlyStart = try c.decodeIfPresent(Bool.self, forKey: .enableEarlyStart) ?? d.enableEarlyStart
        self.enableHumanTakeover = try c.decodeIfPresent(Bool.self, forKey: .enableHumanTakeover) ?? d.enableHumanTakeover
        self.enableContinuousCapture = try c.decodeIfPresent(Bool.self, forKey: .enableContinuousCapture) ?? d.enableContinuousCapture
        self.enableFoveatedCapture = try c.decodeIfPresent(Bool.self, forKey: .enableFoveatedCapture) ?? d.enableFoveatedCapture
        self.foveaCaptureWidth = try c.decodeIfPresent(Int.self, forKey: .foveaCaptureWidth) ?? d.foveaCaptureWidth
        self.speakFeedback = try c.decodeIfPresent(Bool.self, forKey: .speakFeedback) ?? d.speakFeedback
        self.confirmThreshold = try c.decodeIfPresent(Double.self, forKey: .confirmThreshold) ?? d.confirmThreshold
        self.goalDoneThreshold = try c.decodeIfPresent(Double.self, forKey: .goalDoneThreshold) ?? d.goalDoneThreshold
        self.customSafetyPolicy = try c.decodeIfPresent(String.self, forKey: .customSafetyPolicy) ?? d.customSafetyPolicy
        self.takeoverMouseThresholdPx = try c.decodeIfPresent(Double.self, forKey: .takeoverMouseThresholdPx) ?? d.takeoverMouseThresholdPx
        self.clientId = try c.decodeIfPresent(String.self, forKey: .clientId) ?? d.clientId
    }

    public var effectiveQ435bURL: URL {
        q435bURLOverride ?? glitterURL
    }

    public var effectiveSparkscoreURL: URL {
        sparkscoreURLOverride ?? glitterURL
    }

    public var effectiveHubURL: URL? {
        if let hubURLOverride { return hubURLOverride }
        let scheme = glitterURL.scheme?.lowercased() ?? ""
        if scheme == "ws" || scheme == "wss" {
            return glitterURL
        }
        return nil
    }

    public var isUnifiedGlitter: Bool {
        effectiveQ435bURL.absoluteString == effectiveSparkscoreURL.absoluteString
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> TripleLindyConfig {
        var cfg = TripleLindyConfig()
        if let raw = env["TRIPLELINDY_GLITTER_URL"] ?? env["GLITTER_URL"],
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.scheme != nil {
            cfg.glitterURL = url
        }
        if let raw = env["TRIPLELINDY_HUB_URL"],
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.scheme != nil {
            cfg.hubURLOverride = url
        }
        if let raw = env["TRIPLELINDY_Q435B_URL"],
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.scheme != nil {
            cfg.q435bURLOverride = url
        }
        if let raw = env["TRIPLELINDY_SPARKSCORE_URL"],
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.scheme != nil {
            cfg.sparkscoreURLOverride = url
        }
        if let key = env["TRIPLELINDY_API_KEY"] ?? env["SPARKSCORE_API_KEY"], !key.isEmpty {
            cfg.apiKey = key
        }
        if let m = env["TRIPLELINDY_Q435B_MODEL"], !m.isEmpty {
            cfg.q435bModel = m
        }
        if let m = env["TRIPLELINDY_SPARKSCORE_MODEL"], !m.isEmpty {
            cfg.sparkscoreModel = m
        }
        if let mode = env["TRIPLELINDY_SPEED_MODE"], let parsed = DiveSpeedMode(rawValue: mode.lowercased()) {
            cfg.speedMode = parsed
        }
        if let stepsStr = env["TRIPLELINDY_MAX_STEPS"], let steps = Int(stepsStr), steps > 0 {
            cfg.maxSteps = steps
        }
        if let wStr = env["TRIPLELINDY_CAPTURE_WIDTH"], let w = Int(wStr), w >= 640 {
            cfg.maxCaptureWidth = w
        }
        if let wStr = env["TRIPLELINDY_WATCH_WIDTH"], let w = Int(wStr), w >= 384 {
            cfg.watchCaptureWidth = w
        }
        if let dry = env["TRIPLELINDY_DRY_RUN"], ["1", "true", "yes"].contains(dry.lowercased()) {
            cfg.dryRun = true
        }
        if let cid = env["TRIPLELINDY_CLIENT_ID"], !cid.isEmpty {
            cfg.clientId = cid
        }
        if let comp = env["TRIPLELINDY_COMPACT_PROTOCOL"] {
            let l = comp.lowercased()
            if ["1", "true", "yes"].contains(l) {
                cfg.useCompactReflexProtocol = true
            } else if ["0", "false", "no"].contains(l) {
                cfg.useCompactReflexProtocol = false
            }
        }
        if let fov = env["TRIPLELINDY_FOVEATED_CAPTURE"], ["0", "false", "no"].contains(fov.lowercased()) {
            cfg.enableFoveatedCapture = false
        }
        if let fwStr = env["TRIPLELINDY_FOVEA_WIDTH"], let fw = Int(fwStr), fw >= 512 {
            cfg.foveaCaptureWidth = fw
        }
        if let v = env["TRIPLELINDY_VERIFY_DONE"], ["0", "false", "no"].contains(v.lowercased()) {
            cfg.enableDoneVerification = false
        }
        if let v = env["TRIPLELINDY_FRESHNESS_GUARD"], ["0", "false", "no"].contains(v.lowercased()) {
            cfg.enableFreshnessGuard = false
        }
        if let v = env["TRIPLELINDY_CDP_BRIDGE"], ["0", "false", "no"].contains(v.lowercased()) {
            cfg.enableCDPBridge = false
        }
        if let pStr = env["TRIPLELINDY_CDP_PORT"], let p = Int(pStr), p > 0 {
            cfg.cdpPort = p
        }
        return cfg
    }

    public static var configFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent("TripleLindy", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public static func loadSavedOrEnvironment() -> TripleLindyConfig {
        let url = configFileURL
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(TripleLindyConfig.self, from: data) {
            return decoded
        }
        return fromEnvironment()
    }

    public func save() throws {
        let url = Self.configFileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}
