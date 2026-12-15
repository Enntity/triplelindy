// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Speed / reasoning profile for TripleLindy's dual-Sparkle loop.
public enum DiveSpeedMode: String, Codable, CaseIterable, Sendable {
    /// Reflex-first: Q435B runs Bank 0 with `reasoning_effort="off"` unless SparkScore escalates
    /// a tricky frame to Bank 1 (`reasoning_effort="low"`). Fastest Skydive-class response.
    case turbo
    /// Balanced: Bank 0 `reasoning_effort="off"` for direct UI steps, lower threshold for
    /// SparkScore escalation to Bank 1 `reasoning_effort="low"`.
    case balanced
    /// Careful: Q435B runs Bank 1 with `reasoning_effort="low"` on every step and SparkScore
    /// enforces stricter confirmation thresholds.
    case careful

    public var label: String {
        switch self {
        case .turbo: return "Turbo"
        case .balanced: return "Balanced"
        case .careful: return "Careful"
        }
    }
}

/// Configuration for connecting TripleLindy to Glitter (`sparkscore` + `q435b`).
///
/// By default both Sparkles live inside ONE unified `glitter serve-presence` process (e.g.
/// `http://127.0.0.1:8791`). You can optionally override `q435bURL` or `sparkscoreURL` to point
/// at separate Spark boxes or a standalone `glitter serve-sparkscore` on `:8015`.
public struct TripleLindyConfig: Codable, Equatable, Sendable {
    public var glitterURL: URL
    public var q435bURLOverride: URL?
    public var sparkscoreURLOverride: URL?
    public var apiKey: String?

    public var q435bModel: String
    public var sparkscoreModel: String

    public var speedMode: DiveSpeedMode
    public var maxSteps: Int
    public var maxCaptureWidth: Int
    public var jpegQuality: Double

    /// When true, actions are logged and annotated on screen without firing real clicks/keys.
    public var dryRun: Bool
    /// When true, SparkScore gates potentially destructive actions before execution.
    public var enableSafetyGate: Bool
    /// When true, SparkScore checks post-action frames for goal completion & blockers.
    public var enableVisionWatch: Bool
    /// When true, live speech partials can trigger an early first step while the user keeps talking.
    public var enableEarlyStart: Bool
    /// When true, physical mouse movement (> threshold) or Escape immediately cancels the run.
    public var enableHumanTakeover: Bool
    /// When true, short status phrases are spoken back (via Glitter Drama 3 if present, else AVSpeech).
    public var speakFeedback: Bool
    /// Probability threshold for SparkScore `needs_confirm` to pause and prompt the user.
    public var confirmThreshold: Double
    /// Probability threshold for SparkScore `goal_achieved` to conclude immediately.
    public var goalDoneThreshold: Double
    /// Optional custom safety policy appended to the SparkScore Knowledge Pack.
    public var customSafetyPolicy: String
    /// Minimum physical mouse travel in points to trigger human takeover.
    public var takeoverMouseThresholdPx: Double

    public init(
        glitterURL: URL = URL(string: "http://127.0.0.1:8791")!,
        q435bURLOverride: URL? = nil,
        sparkscoreURLOverride: URL? = nil,
        apiKey: String? = nil,
        q435bModel: String = "qwen4-35b-a3b",
        sparkscoreModel: String = "sparkscore-d3",
        speedMode: DiveSpeedMode = .turbo,
        maxSteps: Int = 24,
        maxCaptureWidth: Int = 1280,
        jpegQuality: Double = 0.78,
        dryRun: Bool = false,
        enableSafetyGate: Bool = true,
        enableVisionWatch: Bool = true,
        enableEarlyStart: Bool = true,
        enableHumanTakeover: Bool = true,
        speakFeedback: Bool = false,
        confirmThreshold: Double = 0.55,
        goalDoneThreshold: Double = 0.86,
        customSafetyPolicy: String = "",
        takeoverMouseThresholdPx: Double = 42.0
    ) {
        self.glitterURL = glitterURL
        self.q435bURLOverride = q435bURLOverride
        self.sparkscoreURLOverride = sparkscoreURLOverride
        self.apiKey = apiKey
        self.q435bModel = q435bModel
        self.sparkscoreModel = sparkscoreModel
        self.speedMode = speedMode
        self.maxSteps = maxSteps
        self.maxCaptureWidth = maxCaptureWidth
        self.jpegQuality = jpegQuality
        self.dryRun = dryRun
        self.enableSafetyGate = enableSafetyGate
        self.enableVisionWatch = enableVisionWatch
        self.enableEarlyStart = enableEarlyStart
        self.enableHumanTakeover = enableHumanTakeover
        self.speakFeedback = speakFeedback
        self.confirmThreshold = confirmThreshold
        self.goalDoneThreshold = goalDoneThreshold
        self.customSafetyPolicy = customSafetyPolicy
        self.takeoverMouseThresholdPx = takeoverMouseThresholdPx
    }

    public var effectiveQ435bURL: URL {
        q435bURLOverride ?? glitterURL
    }

    public var effectiveSparkscoreURL: URL {
        sparkscoreURLOverride ?? glitterURL
    }

    /// True when both Sparkles share one Glitter server (serialized GPU lock).
    public var isUnifiedGlitter: Bool {
        effectiveQ435bURL.absoluteString == effectiveSparkscoreURL.absoluteString
    }

    /// Loads config defaults overridden by environment variables.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> TripleLindyConfig {
        var cfg = TripleLindyConfig()
        if let raw = env["TRIPLELINDY_GLITTER_URL"] ?? env["GLITTER_URL"],
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.scheme != nil {
            cfg.glitterURL = url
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
        if let dry = env["TRIPLELINDY_DRY_RUN"], ["1", "true", "yes"].contains(dry.lowercased()) {
            cfg.dryRun = true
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
