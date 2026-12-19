// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import Foundation

/// Health and loaded Sparkle capabilities reported by a Glitter server.
public struct GlitterCapabilities: Codable, Equatable, Sendable {
    public var llm: Bool
    public var scorer: Bool
    public var stt: Bool
    public var tts: Bool
    public var device: String
    public var weightArenaGiB: Double?
    public var memAvailGiB: Double?
    public var loadedSparkles: [String]

    public init(
        llm: Bool = false,
        scorer: Bool = false,
        stt: Bool = false,
        tts: Bool = false,
        device: String = "",
        weightArenaGiB: Double? = nil,
        memAvailGiB: Double? = nil,
        loadedSparkles: [String] = []
    ) {
        self.llm = llm
        self.scorer = scorer
        self.stt = stt
        self.tts = tts
        self.device = device
        self.weightArenaGiB = weightArenaGiB
        self.memAvailGiB = memAvailGiB
        self.loadedSparkles = loadedSparkles
    }
}

/// Telemetry from a single Q435B (`sparkqwen`) generation turn on Glitter.
public struct Q435bTiming: Codable, Equatable, Sendable {
    public var prefillMs: Double
    public var decodeMs: Double
    public var visionMs: Double
    public var tokPerSec: Double
    public var kvBank: Int
    public var promptTokens: Int
    public var completionTokens: Int
    public var cachedTokens: Int
    public var dflash2Steps: Int
    public var dflash2AvgAccept: Double
    public var wallMs: Double

    public init(
        prefillMs: Double = 0,
        decodeMs: Double = 0,
        visionMs: Double = 0,
        tokPerSec: Double = 0,
        kvBank: Int = 0,
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        cachedTokens: Int = 0,
        dflash2Steps: Int = 0,
        dflash2AvgAccept: Double = 0,
        wallMs: Double = 0
    ) {
        self.prefillMs = prefillMs
        self.decodeMs = decodeMs
        self.visionMs = visionMs
        self.tokPerSec = tokPerSec
        self.kvBank = kvBank
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.dflash2Steps = dflash2Steps
        self.dflash2AvgAccept = dflash2AvgAccept
        self.wallMs = wallMs
    }

    public var cacheHitPercent: Double {
        guard promptTokens > 0 else { return 0 }
        return (Double(cachedTokens) / Double(promptTokens)) * 100.0
    }
}

/// Telemetry from a single SparkScore (`d3-ultra`) System-1 pass on Glitter.
public struct SparkScoreTiming: Codable, Equatable, Sendable {
    public var renderMs: Double
    public var engineMs: Double
    public var answerMs: Double
    public var totalMs: Double
    public var wallMs: Double
    public var packStatus: String
    public var packTokens: Int
    public var prefixTokens: Int

    public init(
        renderMs: Double = 0,
        engineMs: Double = 0,
        answerMs: Double = 0,
        totalMs: Double = 0,
        wallMs: Double = 0,
        packStatus: String = "",
        packTokens: Int = 0,
        prefixTokens: Int = 0
    ) {
        self.renderMs = renderMs
        self.engineMs = engineMs
        self.answerMs = answerMs
        self.totalMs = totalMs
        self.wallMs = wallMs
        self.packStatus = packStatus
        self.packTokens = packTokens
        self.prefixTokens = prefixTokens
    }
}

/// Parsed typed answer from Glitter `POST /v1/systemone`.
public struct SystemOneAnswer: Equatable, Sendable {
    public var type: String
    public var noul: Double?
    public var choice: String?
    public var score: Double?
    public var confidence: Double?
    public var probabilities: [String: Double]

    public init(
        type: String,
        noul: Double? = nil,
        choice: String? = nil,
        score: Double? = nil,
        confidence: Double? = nil,
        probabilities: [String: Double] = [:]
    ) {
        self.type = type
        self.noul = noul
        self.choice = choice
        self.score = score
        self.confidence = confidence
        self.probabilities = probabilities
    }
}

/// Full response from Glitter `POST /v1/systemone`.
public struct SystemOneResponse: Equatable, Sendable {
    public var model: String
    public var answers: [String: SystemOneAnswer]
    public var timing: SparkScoreTiming

    public init(model: String, answers: [String: SystemOneAnswer], timing: SparkScoreTiming) {
        self.model = model
        self.answers = answers
        self.timing = timing
    }

    public func noul(_ key: String) -> Double {
        answers[key]?.noul ?? 0.0
    }

    public func choice(_ key: String) -> String {
        answers[key]?.choice ?? ""
    }

    public func score(_ key: String) -> Double {
        answers[key]?.score ?? 0.0
    }
}

/// System-1 screen assessment produced by SparkScore (`d3-ultra` + native ViT).
public struct ScreenAssessment: Equatable, Sendable {
    public var goalAchievedProb: Double
    public var actionEffectProb: Double
    public var blocker: String
    public var blockerConfidence: Double
    public var route: String
    public var routeConfidence: Double
    public var timing: SparkScoreTiming

    public init(
        goalAchievedProb: Double = 0,
        actionEffectProb: Double = 1,
        blocker: String = "none",
        blockerConfidence: Double = 1,
        route: String = "act_fast",
        routeConfidence: Double = 1,
        timing: SparkScoreTiming = SparkScoreTiming()
    ) {
        self.goalAchievedProb = goalAchievedProb
        self.actionEffectProb = actionEffectProb
        self.blocker = blocker
        self.blockerConfidence = blockerConfidence
        self.route = route
        self.routeConfidence = routeConfidence
        self.timing = timing
    }
}

/// System-1 safety gate verdict produced by SparkScore using the cached Knowledge Pack.
public struct SafetyVerdict: Equatable, Sendable {
    public var riskLevel: String
    public var riskScore: Double
    public var needsConfirmProb: Double
    public var matchesGoalProb: Double
    public var localHardBlockReason: String?
    public var timing: SparkScoreTiming

    public init(
        riskLevel: String = "safe",
        riskScore: Double = 0,
        needsConfirmProb: Double = 0,
        matchesGoalProb: Double = 1,
        localHardBlockReason: String? = nil,
        timing: SparkScoreTiming = SparkScoreTiming()
    ) {
        self.riskLevel = riskLevel
        self.riskScore = riskScore
        self.needsConfirmProb = needsConfirmProb
        self.matchesGoalProb = matchesGoalProb
        self.localHardBlockReason = localHardBlockReason
        self.timing = timing
    }

    public func requiresConfirmation(threshold: Double) -> Bool {
        if localHardBlockReason != nil { return true }
        return needsConfirmProb >= threshold || riskLevel == "destructive" || riskLevel == "forbidden"
    }
}

/// Style for on-screen visual annotations drawn on TripleLindy's click-through overlay.
public enum AnnotationStyle: String, Codable, Equatable, Sendable {
    case ring
    case box
    case arrow
}

/// Visual annotation drawn directly over the macOS desktop.
public struct ScreenAnnotation: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// Normalized 0–1000 center/origin coordinates.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var label: String
    public var style: AnnotationStyle
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        x: Double,
        y: Double,
        width: Double = 60,
        height: Double = 36,
        label: String = "",
        style: AnnotationStyle = .ring,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.label = label
        self.style = style
        self.createdAt = createdAt
    }
}

/// Transient ripple feedback shown on the overlay right where TripleLindy clicks.
public struct ClickRipple: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var displayPoint: CGPoint
    public var label: String
    public var timestamp: Date

    public init(id: UUID = UUID(), displayPoint: CGPoint, label: String = "", timestamp: Date = Date()) {
        self.id = id
        self.displayPoint = displayPoint
        self.label = label
        self.timestamp = timestamp
    }
}

/// Concrete macOS desktop actions emitted by Q435B tool calls.
public enum ComputerAction: Equatable, Sendable {
    case click(x: Int, y: Int, button: String, clicks: Int, label: String)
    case move(x: Int, y: Int)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case typeText(text: String, pressEnter: Bool)
    case hotkey(keys: [String])
    case scroll(x: Int, y: Int, dx: Int, dy: Int)
    case openApp(name: String)
    case openURL(url: String)
    case runInTerminal(command: String)
    case annotate(x: Int, y: Int, width: Int, height: Int, label: String, style: AnnotationStyle)
    case clearAnnotations
    case zoom(x: Int, y: Int, width: Int, height: Int)
    case overview
    case wait(ms: Int)
    case speak(text: String)
    case askUser(question: String)
    case done(summary: String)

    public var shortDescription: String {
        switch self {
        case let .click(x, y, button, clicks, label):
            let kind = clicks >= 2 ? "Double-click" : (button == "right" ? "Right-click" : "Click")
            return label.isEmpty ? "\(kind) (\(x), \(y))" : "\(kind) \"\(label)\" (\(x), \(y))"
        case let .move(x, y):
            return "Move cursor (\(x), \(y))"
        case let .drag(fx, fy, tx, ty):
            return "Drag (\(fx), \(fy)) -> (\(tx), \(ty))"
        case let .typeText(text, enter):
            let preview = text.count > 36 ? String(text.prefix(36)) + "..." : text
            return enter ? "Type \"\(preview)\" + Enter" : "Type \"\(preview)\""
        case let .hotkey(keys):
            return "Hotkey \(keys.joined(separator: "+"))"
        case let .scroll(x, y, dx, dy):
            return "Scroll (\(dx), \(dy)) at (\(x), \(y))"
        case let .openApp(name):
            return "Open app \(name)"
        case let .openURL(url):
            return "Open URL \(url)"
        case let .runInTerminal(cmd):
            let preview = cmd.count > 40 ? String(cmd.prefix(40)) + "..." : cmd
            return "Run in Terminal: \(preview)"
        case let .annotate(_, _, _, _, label, style):
            return "Annotate (\(style.rawValue)) \"\(label)\""
        case .clearAnnotations:
            return "Clear annotations"
        case let .zoom(x, y, w, h):
            return "Zoom (\(x), \(y)) \(w)x\(h)"
        case .overview:
            return "Zoom out to full display"
        case let .wait(ms):
            return "Wait \(ms) ms"
        case let .speak(text):
            return "Say \"\(text)\""
        case let .askUser(question):
            return "Ask: \(question)"
        case let .done(summary):
            return "Done: \(summary)"
        }
    }

    public var isPurelyObservationalOrControl: Bool {
        switch self {
        case .annotate, .clearAnnotations, .zoom, .overview, .wait, .speak, .askUser, .done, .move:
            return true
        default:
            return false
        }
    }

    public var isReadOnlyOrNavigation: Bool {
        switch self {
        case .scroll, .move, .annotate, .clearAnnotations, .zoom, .overview, .wait, .speak, .askUser, .done:
            return true
        default:
            return false
        }
    }
}

/// Compact summary of one interactive UI element read from macOS Accessibility.
public struct UIElementHint: Codable, Equatable, Sendable {
    public var role: String
    public var title: String
    public var valuePreview: String
    /// Normalized 0–1000 center on the active display.
    public var normX: Int
    public var normY: Int

    public init(role: String, title: String, valuePreview: String = "", normX: Int, normY: Int) {
        self.role = role
        self.title = title
        self.valuePreview = valuePreview
        self.normX = normX
        self.normY = normY
    }
}

/// Snapshot of macOS desktop context captured at the start of each step.
public struct DesktopContext: Equatable, Sendable {
    public var frontmostApp: String
    public var windowTitle: String
    public var activeURL: String
    public var pageTextPreview: String
    public var displayBounds: CGRect
    public var elements: [UIElementHint]

    public init(
        frontmostApp: String = "",
        windowTitle: String = "",
        activeURL: String = "",
        pageTextPreview: String = "",
        displayBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900),
        elements: [UIElementHint] = []
    ) {
        self.frontmostApp = frontmostApp
        self.windowTitle = windowTitle
        self.activeURL = activeURL
        self.pageTextPreview = pageTextPreview
        self.displayBounds = displayBounds
        self.elements = elements
    }

    public func compactPromptSummary(maxElements: Int = 28) -> String {
        var lines: [String] = []
        if !frontmostApp.isEmpty {
            if windowTitle.isEmpty {
                lines.append("App: \(frontmostApp)")
            } else {
                lines.append("App: \(frontmostApp) | Window: \(windowTitle)")
            }
        }
        if !activeURL.isEmpty {
            lines.append("Active URL: \(activeURL)")
        }
        if !pageTextPreview.isEmpty {
            lines.append("Visible DOM text excerpt:\n\(pageTextPreview)")
        }
        if !elements.isEmpty {
            lines.append("Interactive UI elements (normalized 0-1000 center):")
            for el in elements.prefix(maxElements) {
                let val = el.valuePreview.isEmpty ? "" : " val=\"\(el.valuePreview)\""
                lines.append("- [\(el.role)] \"\(el.title)\"\(val) @ (\(el.normX), \(el.normY))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Captured frame ready for both Q435B ViT and SparkScore ViT.
public struct CapturedFrame: Equatable, Sendable {
    public var jpegData: Data
    public var width: Int
    public var height: Int
    /// Global display rect corresponding to this frame's `0..1000` coordinate grid
    /// (equals the focused active-window crop when `isFoveated == true`, or the full display otherwise).
    public var displayBounds: CGRect
    /// Full bounds of the monitor containing this frame (always the complete `SCDisplay.frame`).
    public var fullDisplayBounds: CGRect
    /// True when ScreenCaptureKit cropped tightly onto the active frontmost window (`sourceRect`).
    public var isFoveated: Bool
    /// Name of the frontmost app when `isFoveated == true`.
    public var focusedAppName: String
    public var capturedAt: Date
    public var fingerprint: UInt64

    public init(
        jpegData: Data,
        width: Int,
        height: Int,
        displayBounds: CGRect,
        fullDisplayBounds: CGRect? = nil,
        isFoveated: Bool = false,
        focusedAppName: String = "",
        capturedAt: Date = Date(),
        fingerprint: UInt64 = 0
    ) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.displayBounds = displayBounds
        self.fullDisplayBounds = fullDisplayBounds ?? displayBounds
        self.isFoveated = isFoveated
        self.focusedAppName = focusedAppName
        self.capturedAt = capturedAt
        self.fingerprint = fingerprint
    }

    public var dataURL: String {
        "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
    }
}

/// Pending confirmation request surfaced in the floating pill when SparkScore flags risk.
public struct ConfirmationPrompt: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var action: ComputerAction
    public var verdict: SafetyVerdict
    public var reason: String

    public init(id: UUID = UUID(), action: ComputerAction, verdict: SafetyVerdict, reason: String) {
        self.id = id
        self.action = action
        self.verdict = verdict
        self.reason = reason
    }
}

/// High-level lifecycle phase shown in the TripleLindy floating pill.
public enum DivePhase: Equatable, Sendable {
    case idle
    case warming
    case listening
    case acting(step: Int, description: String)
    case awaitingConfirmation(ConfirmationPrompt)
    case pausedByUser(reason: String)
    case needsUserInput(question: String)
    case completed(summary: String)
    case failed(message: String)

    public var isRunning: Bool {
        switch self {
        case .warming, .acting, .awaitingConfirmation:
            return true
        default:
            return false
        }
    }

    public var statusLabel: String {
        switch self {
        case .idle: return "Ready"
        case .warming: return "Warming Q435B Bank 0…"
        case .listening: return "Listening…"
        case let .acting(step, desc): return "Step \(step): \(desc)"
        case let .awaitingConfirmation(prompt): return "Confirm: \(prompt.action.shortDescription)"
        case let .pausedByUser(reason): return "Paused (\(reason))"
        case let .needsUserInput(q): return q
        case let .completed(summary): return summary
        case let .failed(msg): return "Error: \(msg)"
        }
    }
}

/// One trace row recorded during a TripleLindy run for the live HUD and CLI output.
public struct StepTraceEntry: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var step: Int
    public var timestamp: Date
    public var bankUsed: Int
    public var effortUsed: String
    public var actionDescription: String
    public var q435bTiming: Q435bTiming?
    public var sparkScoreTiming: SparkScoreTiming?
    public var safetyRisk: String?
    public var goalProb: Double?
    public var note: String

    public init(
        id: UUID = UUID(),
        step: Int,
        timestamp: Date = Date(),
        bankUsed: Int = 0,
        effortUsed: String = "off",
        actionDescription: String,
        q435bTiming: Q435bTiming? = nil,
        sparkScoreTiming: SparkScoreTiming? = nil,
        safetyRisk: String? = nil,
        goalProb: Double? = nil,
        note: String = ""
    ) {
        self.id = id
        self.step = step
        self.timestamp = timestamp
        self.bankUsed = bankUsed
        self.effortUsed = effortUsed
        self.actionDescription = actionDescription
        self.q435bTiming = q435bTiming
        self.sparkScoreTiming = sparkScoreTiming
        self.safetyRisk = safetyRisk
        self.goalProb = goalProb
        self.note = note
    }
}
