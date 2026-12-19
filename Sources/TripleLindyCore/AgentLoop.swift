// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import Foundation

/// Outcome of a finished `TripleLindyEngine` run (used by CLI and automated tests).
public struct DiveRunOutcome: Equatable, Sendable {
    public var goal: String
    public var finalPhase: DivePhase
    public var stepsExecuted: Int
    public var trace: [StepTraceEntry]
    public var annotations: [ScreenAnnotation]

    public init(
        goal: String,
        finalPhase: DivePhase,
        stepsExecuted: Int,
        trace: [StepTraceEntry],
        annotations: [ScreenAnnotation]
    ) {
        self.goal = goal
        self.finalPhase = finalPhase
        self.stepsExecuted = stepsExecuted
        self.trace = trace
        self.annotations = annotations
    }
}

/// Callback invoked when SparkScore (or a local hard-stop) requires confirmation in headless/CLI mode.
public typealias ConfirmationHandler = @Sendable (ConfirmationPrompt) async -> Bool

/// The core TripleLindy three-board orchestrator on Glitter:
/// - Board 1: SparkScore (`d3-ultra` 27B + ViT) — 640px live vision watch, cached safety Knowledge
///   Pack gate, early-start readiness, and fast/careful routing (~107–180 ms, zero generated tokens).
/// - Board 2: Q435B Bank 0 (`Qwen4-35B-A3B` + DFlash2 + ViT, `reasoning_effort="off"`) — hot reflex
///   KV prefix cache (Slot 0 + Slot 1) at 1024px.
/// - Board 3: Q435B Bank 1 (`Qwen4-35B-A3B`, `reasoning_effort="low"`) — dedicated careful-reasoning
///   bank escalated only when SparkScore flags a complex/recovery screen, never evicting Bank 0.
///
/// Supports both direct Glitter HTTP/SSE (`http://<spark>:8791`) and the co-located binary
/// WebSocket Hub (`ws://<spark>:8792/ws/dive`) for zero-base64 frame uploads, single-RTT coalesced
/// steps, and multi-client KV-bank pinning on one GB10.
@MainActor
public final class TripleLindyEngine: ObservableObject {
    @Published public var config: TripleLindyConfig
    @Published public private(set) var phase: DivePhase = .idle
    @Published public private(set) var capabilities: GlitterCapabilities = GlitterCapabilities()
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var currentGoal: String = ""
    @Published public private(set) var lastQ435bTiming: Q435bTiming?
    @Published public private(set) var lastSparkScoreTiming: SparkScoreTiming?
    @Published public private(set) var lastCaptureTiming: CaptureMicroTiming?
    @Published public private(set) var lastAssessment: ScreenAssessment?
    @Published public private(set) var lastSafetyVerdict: SafetyVerdict?
    @Published public private(set) var trace: [StepTraceEntry] = []
    @Published public private(set) var activeAnnotations: [ScreenAnnotation] = []
    @Published public private(set) var activeRipples: [ClickRipple] = []
    @Published public private(set) var activeDisplayBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    @Published public private(set) var activeFocusBounds: CGRect? = nil
    @Published public private(set) var activeFocusAppName: String = ""
    @Published public private(set) var streamingPreview: String = ""
    @Published public private(set) var hubActiveClients: Int = 1
    @Published public private(set) var assignedPrimaryBank: Int = 0

    private var backend: any GlitterBackend
    private let capturer: any ScreenCapturer
    private let contextProvider: any DesktopContextProvider
    private let actuator: any DesktopActuator
    private let takeoverMonitor: TakeoverMonitor?
    private var cdpBridge: CDPBrowserBridge?
    private let onSpeak: (@MainActor (String) -> Void)?
    private let externalConfirmationHandler: ConfirmationHandler?

    private var activeTask: Task<DiveRunOutcome, Never>?
    private var pendingConfirmation: CheckedContinuation<Bool, Never>?
    private var pendingUserRedirect: String?
    private var lastEarlyStartProbeText: String = ""
    private var earlyStartInFlight: Bool = false
    private var bank0Warmed: Bool = false
    private var frameUploadCounter: UInt64 = 0

    public init(
        config: TripleLindyConfig = .loadSavedOrEnvironment(),
        backend: (any GlitterBackend)? = nil,
        capturer: (any ScreenCapturer)? = nil,
        contextProvider: (any DesktopContextProvider)? = nil,
        actuator: (any DesktopActuator)? = nil,
        enableTakeoverMonitor: Bool = true,
        externalConfirmationHandler: ConfirmationHandler? = nil,
        onSpeak: (@MainActor (String) -> Void)? = nil
    ) {
        self.config = config
        self.backend = backend ?? Self.makeDefaultBackend(config: config)
        self.capturer = capturer ?? MacScreenCapture()
        self.contextProvider = contextProvider ?? MacAccessibilityInspector()
        self.actuator = actuator ?? MacActuator()
        self.takeoverMonitor = enableTakeoverMonitor
            ? TakeoverMonitor(thresholdPx: config.takeoverMouseThresholdPx)
            : nil
        self.cdpBridge = config.enableCDPBridge ? CDPBrowserBridge(port: config.cdpPort) : nil
        self.externalConfirmationHandler = externalConfirmationHandler
        self.onSpeak = onSpeak
    }

    public nonisolated static func makeDefaultBackend(config: TripleLindyConfig) -> any GlitterBackend {
        if let hubURL = config.effectiveHubURL {
            return HubGlitterClient(config: config, wsURL: hubURL)
        }
        return GlitterClient(config: config)
    }

    public func updateConfig(_ newConfig: TripleLindyConfig) {
        self.config = newConfig
        self.backend = Self.makeDefaultBackend(config: newConfig)
        self.cdpBridge = newConfig.enableCDPBridge ? CDPBrowserBridge(port: newConfig.cdpPort) : nil
        self.bank0Warmed = false
        self.isConnected = false
    }

    /// Checks Glitter `/health` (or Hub WebSocket `hello`), receives KV bank lease, and pre-warms
    /// our assigned primary Q435B bank (Slot 0).
    @discardableResult
    public func connectAndWarm() async throws -> GlitterCapabilities {
        phase = .warming
        let caps = try await backend.checkHealth()
        capabilities = caps
        isConnected = caps.llm || caps.scorer

        if let hub = backend as? any FastHubBackend {
            assignedPrimaryBank = hub.assignedPrimaryBank
            hubActiveClients = hub.activeHubClients
        } else {
            assignedPrimaryBank = 0
            hubActiveClients = 1
        }

        if caps.llm {
            let warmCompact = config.useCompactReflexProtocol && config.speedMode != .careful
            let warmTiming = try await backend.warmQ435b(
                messages: SystemPrompts.warmMessages(compact: warmCompact),
                tools: warmCompact ? [] : SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: assignedPrimaryBank
            )
            lastQ435bTiming = warmTiming
            bank0Warmed = true
        }
        if case .warming = phase {
            phase = .idle
        }
        return caps
    }

    public func startGoal(_ goal: String) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if phase.isRunning {
            injectLiveRedirect(trimmed)
            return
        }

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else {
                return DiveRunOutcome(goal: trimmed, finalPhase: .idle, stepsExecuted: 0, trace: [], annotations: [])
            }
            return await self.runGoalAndWait(trimmed)
        }
    }

    @discardableResult
    public func runGoalAndWait(_ goal: String) async -> DiveRunOutcome {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return DiveRunOutcome(goal: "", finalPhase: .idle, stepsExecuted: 0, trace: [], annotations: [])
        }

        currentGoal = trimmed
        pendingUserRedirect = nil
        streamingPreview = ""
        trace = []
        lastAssessment = nil
        lastSafetyVerdict = nil

        if !isConnected {
            do {
                _ = try await connectAndWarm()
            } catch {
                phase = .failed(message: "Cannot reach Glitter at \(config.effectiveQ435bURL.absoluteString): \(error.localizedDescription)")
                return makeOutcome(steps: 0)
            }
        } else if !bank0Warmed && capabilities.llm {
            let warmCompact = config.useCompactReflexProtocol && config.speedMode != .careful
            if let wt = try? await backend.warmQ435b(
                messages: SystemPrompts.warmMessages(compact: warmCompact),
                tools: warmCompact ? [] : SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: assignedPrimaryBank
            ) {
                lastQ435bTiming = wt
                bank0Warmed = true
            }
        }

        guard capabilities.llm else {
            phase = .failed(message: GlitterError.sparkleUnavailable("q435b (sparkqwen)").localizedDescription)
            return makeOutcome(steps: 0)
        }

        // Bring up continuous ScreenCaptureKit stream so subsequent frames take <5 ms!
        if config.enableContinuousCapture {
            let streamMax = max(config.maxCaptureWidth, config.carefulCaptureWidth)
            await capturer.startStreamIfSupported(maxWidth: streamMax)
        }

        if config.enableHumanTakeover && !config.dryRun {
            takeoverMonitor?.start { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.pauseForHumanTakeover(reason: reason)
                }
            }
        }
        defer {
            takeoverMonitor?.stop()
            activeFocusBounds = nil
            activeFocusAppName = ""
        }

        var textHistory: [[String: Any]] = []
        var lastActionDesc: String? = nil
        var lastActionSucceeded = false
        var lastActionWasObservational = false
        var consecutiveNoEffect = 0
        var consecutiveLoadingWaits = 0
        var consecutiveUnparsed = 0
        var prematureDoneNudges = 0
        var doneVerificationRetries = 0
        var consecutiveStaleAborts = 0
        var stepsExecuted = 0
        var recentActionSignatures: [String] = []
        var lastCaptureBounds: CGRect? = nil
        var pendingZoomRect: CGRect? = nil
        var forceOverviewNextStep = false
        var forceBank1NextStep = false
        // Lock protocol once per run so Bank 0 & Bank 1 share identical tool schemas and KV history!
        let runUsesCompact = config.useCompactReflexProtocol && config.speedMode != .careful
        resetLiveRunLog(goal: trimmed)

        for step in 1...max(1, config.maxSteps) {
            if Task.isCancelled {
                if case .pausedByUser = phase {} else {
                    phase = .pausedByUser(reason: "Cancelled")
                }
                appendLiveRunLog("EXIT step \(step) cancelled (\(phase.statusLabel))")
                return makeOutcome(steps: stepsExecuted)
            }

            phase = .acting(step: step, description: "Looking at screen…")

            // Step-1 TTFA Fast Path: in `.turbo` mode, skip redundant pre-action SparkScore watch
            // on step 1 and jump straight to Q435B Bank 0 (cuts TTFA by ~160 ms!).
            let shouldRunVisionWatch = config.enableVisionWatch
                && capabilities.scorer
                && !(config.speedMode == .turbo && step == 1 && lastActionDesc == nil)

            let wantCarefulCapture = config.speedMode == .careful || consecutiveNoEffect >= 1 || forceBank1NextStep

            // Foveated Active-Window Capture & On-Demand Retina Zoom:
            // If Q435B requested `zoom(x, y, w, h)`, grab a native 2× Retina close-up of that rect for one step;
            // otherwise stay stably locked onto the active window (never flip-flopping on minor no-effect ticks).
            let activeZoomRect = pendingZoomRect
            pendingZoomRect = nil
            let foveaRegion: FoveaRegion? = {
                if activeZoomRect != nil { return nil }
                guard config.enableFoveatedCapture, !forceOverviewNextStep else {
                    return nil
                }
                guard let candidate = capturer.activeWindowFovea(padding: 32) else { return nil }
                if step == 1 && Self.goalLikelyTargetsDifferentApp(goal: currentGoal, frontmostApp: candidate.appName) {
                    return nil
                }
                return candidate
            }()
            forceOverviewNextStep = false

            let targetFocusRect = activeZoomRect ?? foveaRegion?.rect
            let targetFocusLabel = activeZoomRect != nil ? "Zoom" : (foveaRegion?.appName ?? "")

            let actionCapWidth: Int
            let watchCapWidth: Int
            if activeZoomRect != nil {
                actionCapWidth = max(config.foveaCaptureWidth, 1024)
                watchCapWidth = shouldRunVisionWatch ? min(config.watchCaptureWidth, 512) : 0
            } else if foveaRegion != nil {
                actionCapWidth = wantCarefulCapture ? max(config.foveaCaptureWidth, 1024) : config.foveaCaptureWidth
                watchCapWidth = shouldRunVisionWatch ? min(config.watchCaptureWidth, 512) : 0
            } else {
                actionCapWidth = wantCarefulCapture ? config.carefulCaptureWidth : config.maxCaptureWidth
                watchCapWidth = shouldRunVisionWatch ? config.watchCaptureWidth : 0
            }

            // 1. Run GPU dual-scale frame capture AND batched AX inspection CONCURRENTLY!
            let frame: CapturedFrame
            let watchFrame: CapturedFrame?
            let capTiming: CaptureMicroTiming
            let preInferenceState: WindowStateToken
            var desktopCtx: DesktopContext
            do {
                let targetInspectBounds = targetFocusRect ?? activeDisplayBounds
                async let capTask = capturer.captureDualScale(
                    actionMaxWidth: actionCapWidth,
                    actionQuality: config.jpegQuality,
                    watchMaxWidth: watchCapWidth,
                    watchQuality: config.watchJpegQuality,
                    focusRect: targetFocusRect,
                    focusedAppName: targetFocusLabel
                )
                async let axTask = contextProvider.inspect(displayBounds: targetInspectBounds)
                let capRes = try await capTask
                frame = capRes.actionFrame
                watchFrame = capRes.watchFrame
                capTiming = capRes.timing
                preInferenceState = capturer.captureWindowStateToken()
                activeDisplayBounds = frame.fullDisplayBounds
                activeFocusBounds = frame.isFoveated ? frame.displayBounds : nil
                activeFocusAppName = frame.isFoveated ? frame.focusedAppName : ""
                // If capture bounds differed from initial estimate, re-inspect quickly with exact bounds.
                let initialCtx = await axTask
                if initialCtx.displayBounds != frame.displayBounds {
                    desktopCtx = await contextProvider.inspect(displayBounds: frame.displayBounds)
                } else {
                    desktopCtx = initialCtx
                }
                // Optional <5 ms native Swift Chrome CDP enrichment (0.00 ms negative-cached when CDP port is closed).
                if config.enableCDPBridge, let cdp = cdpBridge,
                   CDPBrowserBridge.isChromiumApp(desktopCtx.frontmostApp),
                   let cdpSnap = await cdp.inspectActiveTab(
                       frontmostApp: desktopCtx.frontmostApp,
                       windowTitle: desktopCtx.windowTitle,
                       windowBounds: preInferenceState.frontmostWindowBounds,
                       captureBounds: frame.displayBounds
                   ) {
                    if !cdpSnap.url.isEmpty { desktopCtx.activeURL = cdpSnap.url }
                    if !cdpSnap.title.isEmpty { desktopCtx.windowTitle = cdpSnap.title }
                    if !cdpSnap.textPreview.isEmpty { desktopCtx.pageTextPreview = cdpSnap.textPreview }
                    if !cdpSnap.elements.isEmpty {
                        desktopCtx.elements = Array((cdpSnap.elements + desktopCtx.elements).prefix(28))
                    }
                }
            } catch {
                appendLiveRunLog("EXIT step \(step) capture-error: \(error.localizedDescription)")
                phase = .failed(message: error.localizedDescription)
                return makeOutcome(steps: stepsExecuted)
            }
            lastCaptureTiming = capTiming
            let viewportChanged: Bool = {
                guard let prev = lastCaptureBounds else { return false }
                return abs(prev.origin.x - frame.displayBounds.origin.x) > 24
                    || abs(prev.origin.y - frame.displayBounds.origin.y) > 24
                    || abs(prev.width - frame.displayBounds.width) > 24
                    || abs(prev.height - frame.displayBounds.height) > 24
            }()
            lastCaptureBounds = frame.displayBounds

            if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

            var assessment: ScreenAssessment? = nil
            var kvBank = assignedPrimaryBank
            var reasoningEffort = config.speedMode == .careful ? "low" : "off"
            let chatResp: Q435bChatResponse

            let redirectNote = pendingUserRedirect
            pendingUserRedirect = nil

            // 2+3. Execute via Coalesced Single-RTT Binary Hub OR Direct Glitter HTTP/SSE!
            let useCompactProtocol = runUsesCompact
            let allowDoneShortCircuit = config.allowSparkScoreAutoComplete
                && lastActionSucceeded
                && stepsExecuted >= 1
                && !lastActionWasObservational
            if let hub = backend as? any FastHubBackend {
                do {
                    frameUploadCounter &+= 1
                    try await hub.pushBinaryFrame(
                        seq: frameUploadCounter,
                        actionFrame: frame,
                        watchFrame: watchFrame,
                        awaitAck: false
                    )
                    let watchPayload = shouldRunVisionWatch
                        ? SystemPrompts.screenWatchPayload(goal: currentGoal, lastAction: lastActionDesc, desktopContext: desktopCtx)
                        : nil
                    let messagesWithPlaceholder = SystemPrompts.buildQ435bMessages(
                        goal: currentGoal,
                        textHistory: textHistory,
                        currentFrame: frame,
                        desktopContext: desktopCtx,
                        assessment: lastAssessment,
                        stepNumber: step,
                        pendingUserRedirect: redirectNote,
                        imageURLOverride: "__FRAME__",
                        compact: useCompactProtocol,
                        viewportChanged: viewportChanged
                    )
                    phase = .acting(step: step, description: shouldRunVisionWatch ? "GB10 Hub (watch + Q435B)…" : "GB10 Hub (Q435B B\(hub.assignedPrimaryBank))…")
                    streamingPreview = ""

                    let effectiveNoEffect = forceBank1NextStep ? max(consecutiveNoEffect, 2) : consecutiveNoEffect
                    forceBank1NextStep = false
                    let stepRes = try await hub.executeCoalescedStep(
                        stepNumber: step,
                        speedMode: config.speedMode,
                        consecutiveNoEffect: effectiveNoEffect,
                        goalDoneThreshold: config.goalDoneThreshold,
                        allowDoneShortCircuit: allowDoneShortCircuit,
                        watchPayload: watchPayload,
                        chatMessagesWithPlaceholder: messagesWithPlaceholder,
                        tools: useCompactProtocol ? [] : SystemPrompts.q435bTools,
                        maxTokens: useCompactProtocol ? 96 : (wantCarefulCapture ? 512 : 256),
                        onEvent: { [weak self] ev in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                switch ev {
                                case let .toolNameStarted(_, name):
                                    self.phase = .acting(step: step, description: "Q435B -> \(name)…")
                                case let .contentDelta(frag):
                                    self.streamingPreview += frag
                                case .reasoningDelta:
                                    break
                                }
                            }
                        }
                    )

                    if let wr = stepRes.watchResponse {
                        let parsed = parseAssessment(from: wr)
                        assessment = parsed
                        lastAssessment = parsed
                        lastSparkScoreTiming = wr.timing
                        if step > 1 && parsed.actionEffectProb < 0.35 {
                            consecutiveNoEffect += 1
                        } else if lastActionSucceeded {
                            consecutiveNoEffect = 0
                        }
                    }

                    if let scReason = stepRes.shortCircuitReason {
                        if scReason == "goal_achieved" {
                            let pct = Int(((assessment?.goalAchievedProb ?? 0.94) * 100).rounded())
                            let summary = "Goal verified complete on screen (SparkScore \(pct)%)."
                            appendLiveRunLog("EXIT step \(step) shortCircuit(goal_achieved \(pct)%)")
                            trace.append(StepTraceEntry(
                                step: step,
                                actionDescription: "Verified complete by SparkScore",
                                sparkScoreTiming: assessment?.timing,
                                goalProb: assessment?.goalAchievedProb,
                                note: summary
                            ))
                            phase = .completed(summary: summary)
                            if config.speakFeedback { onSpeak?(summary) }
                            return makeOutcome(steps: stepsExecuted)
                        } else {
                            let msg = scReason == "captcha_or_bot_check"
                                ? "CAPTCHA or human verification detected. Complete it directly, then resume TripleLindy."
                                : "Authentication or password prompt detected. Sign in directly, then resume TripleLindy."
                            appendLiveRunLog("EXIT step \(step) shortCircuit(\(scReason))")
                            trace.append(StepTraceEntry(
                                step: step,
                                actionDescription: "Paused (\(scReason))",
                                sparkScoreTiming: assessment?.timing,
                                goalProb: assessment?.goalAchievedProb,
                                note: msg
                            ))
                            phase = .needsUserInput(question: msg)
                            return makeOutcome(steps: stepsExecuted)
                        }
                    }

                    kvBank = stepRes.assignedKvBank
                    reasoningEffort = stepRes.assignedEffort
                    guard let resp = stepRes.chatResponse else {
                        appendLiveRunLog("EXIT step \(step) hub-empty-response")
                        phase = .failed(message: "Hub returned empty chat response")
                        return makeOutcome(steps: stepsExecuted)
                    }
                    chatResp = resp
                } catch GlitterError.cancelled {
                    if case .pausedByUser = phase {} else { phase = .pausedByUser(reason: "Interrupted") }
                    appendLiveRunLog("EXIT step \(step) cancelled(\(phase.statusLabel))")
                    return makeOutcome(steps: stepsExecuted)
                } catch {
                    if Task.isCancelled {
                        if case .pausedByUser = phase {} else { phase = .pausedByUser(reason: "Interrupted") }
                        appendLiveRunLog("EXIT step \(step) cancelled(\(phase.statusLabel))")
                        return makeOutcome(steps: stepsExecuted)
                    }
                    appendLiveRunLog("EXIT step \(step) hub-error: \(error.localizedDescription)")
                    phase = .failed(message: error.localizedDescription)
                    return makeOutcome(steps: stepsExecuted)
                }
            } else {
                // Direct Glitter HTTP/SSE path (2-step sequential on unified Glitter or split Sparks).
                if shouldRunVisionWatch {
                    phase = .acting(step: step, description: "SparkScore watching…")
                    let watch = SystemPrompts.screenWatchPayload(
                        goal: currentGoal,
                        lastAction: lastActionDesc,
                        desktopContext: desktopCtx
                    )
                    let imgForWatch = (watchFrame ?? frame).dataURL
                    do {
                        let s1 = try await backend.scoreSystemOne(
                            state: watch.state,
                            knowledge: nil,
                            images: [imgForWatch],
                            remember: false,
                            priority: nil,
                            questions: watch.questions
                        )
                        let parsed = parseAssessment(from: s1)
                        assessment = parsed
                        lastAssessment = parsed
                        lastSparkScoreTiming = s1.timing

                        if (parsed.blocker == "auth_prompt" || parsed.blocker == "captcha_or_bot_check")
                            && parsed.blockerConfidence >= 0.65 {
                            let msg = parsed.blocker == "captcha_or_bot_check"
                                ? "CAPTCHA or human verification detected. Complete it directly, then resume TripleLindy."
                                : "Authentication or password prompt detected. Sign in directly, then resume TripleLindy."
                            trace.append(StepTraceEntry(
                                step: step,
                                actionDescription: "Paused (\(parsed.blocker))",
                                sparkScoreTiming: s1.timing,
                                goalProb: parsed.goalAchievedProb,
                                note: msg
                            ))
                            phase = .needsUserInput(question: msg)
                            return makeOutcome(steps: stepsExecuted)
                        }

                        if allowDoneShortCircuit && step > 1 && parsed.goalAchievedProb >= config.goalDoneThreshold && parsed.route == "done" {
                            let summary = "Goal verified complete on screen (SparkScore \(Int((parsed.goalAchievedProb * 100).rounded()))%)."
                            appendLiveRunLog("EXIT step \(step) direct-shortCircuit(goal_achieved)")
                            trace.append(StepTraceEntry(
                                step: step,
                                actionDescription: "Verified complete by SparkScore",
                                sparkScoreTiming: s1.timing,
                                goalProb: parsed.goalAchievedProb,
                                note: summary
                            ))
                            phase = .completed(summary: summary)
                            if config.speakFeedback { onSpeak?(summary) }
                            return makeOutcome(steps: stepsExecuted)
                        }

                        if step > 1 && parsed.blocker == "loading" && parsed.blockerConfidence >= 0.70 && consecutiveLoadingWaits < 2 {
                            consecutiveLoadingWaits += 1
                            phase = .acting(step: step, description: "Waiting for screen to finish loading…")
                            _ = await capturer.waitForVisualChange(
                                afterSequence: capturer.currentFrameSequence(),
                                minDelta: 0.004,
                                settleMs: 40,
                                timeoutMs: 450
                            )
                            continue
                        }
                        consecutiveLoadingWaits = 0

                        if step > 1 && parsed.actionEffectProb < 0.35 {
                            consecutiveNoEffect += 1
                        } else if lastActionSucceeded {
                            consecutiveNoEffect = 0
                        }
                    } catch GlitterError.gpuBusy {
                        // Non-fatal: proceed straight to Q435B.
                    } catch {
                        trace.append(StepTraceEntry(
                            step: step,
                            actionDescription: "SparkScore watch skipped",
                            note: error.localizedDescription
                        ))
                    }
                }

                if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

                let effectiveNoEffect = forceBank1NextStep ? max(consecutiveNoEffect, 2) : consecutiveNoEffect
                forceBank1NextStep = false
                let board = selectQ435bBoard(
                    assessment: assessment,
                    consecutiveNoEffect: effectiveNoEffect
                )
                kvBank = board.kvBank
                reasoningEffort = board.reasoningEffort

                let useCompactHere = runUsesCompact
                let messages = SystemPrompts.buildQ435bMessages(
                    goal: currentGoal,
                    textHistory: textHistory,
                    currentFrame: frame,
                    desktopContext: desktopCtx,
                    assessment: assessment,
                    stepNumber: step,
                    pendingUserRedirect: redirectNote,
                    compact: useCompactHere,
                    viewportChanged: viewportChanged
                )

                let bankLabel = kvBank == 0 ? "Bank 0 reflex" : "Bank 1 careful"
                phase = .acting(step: step, description: "Q435B (\(bankLabel))…")
                streamingPreview = ""

                do {
                    chatResp = try await backend.chatQ435b(
                        messages: messages,
                        tools: useCompactHere ? [] : SystemPrompts.q435bTools,
                        reasoningEffort: reasoningEffort,
                        kvBank: kvBank,
                        maxTokens: useCompactHere ? 96 : (kvBank == 0 ? 256 : 512),
                        toolChoice: "auto",
                        stream: true,
                        onEvent: { [weak self] ev in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                switch ev {
                                case let .toolNameStarted(_, name):
                                    self.phase = .acting(step: step, description: "Q435B -> \(name)…")
                                case let .contentDelta(frag):
                                    self.streamingPreview += frag
                                case .reasoningDelta:
                                    break
                                }
                            }
                        }
                    )
                } catch GlitterError.cancelled {
                    if case .pausedByUser = phase {} else { phase = .pausedByUser(reason: "Interrupted") }
                    return makeOutcome(steps: stepsExecuted)
                } catch {
                    if Task.isCancelled {
                        if case .pausedByUser = phase {} else { phase = .pausedByUser(reason: "Interrupted") }
                        return makeOutcome(steps: stepsExecuted)
                    }
                    phase = .failed(message: error.localizedDescription)
                    return makeOutcome(steps: stepsExecuted)
                }
            }

            lastQ435bTiming = chatResp.timing
            if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

            // Support BOTH native OpenAI tool_calls AND ultra-compact 1-line reflex actions (`click(x,y)`).
            let parsedCompactCalls = chatResp.toolCalls.isEmpty
                ? SystemPrompts.parseCompactActions(chatResp.content)
                : []
            let effectiveToolCalls = chatResp.toolCalls.isEmpty ? parsedCompactCalls : chatResp.toolCalls
            let usedCompactText = chatResp.toolCalls.isEmpty && !parsedCompactCalls.isEmpty

            if effectiveToolCalls.isEmpty {
                let text = chatResp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawPreview = String(text.prefix(140)).replacingOccurrences(of: "\n", with: " ")
                consecutiveUnparsed += 1
                consecutiveNoEffect += 2
                forceOverviewNextStep = true
                appendLiveRunLog(
                    "step \(step) [UNPARSED #\(consecutiveUnparsed) B\(kvBank):\(reasoningEffort) finish=\(chatResp.finishReason)] raw=\"\(rawPreview)\""
                )
                if consecutiveUnparsed < 3 && step < config.maxSteps {
                    if !text.isEmpty {
                        textHistory.append(["role": "assistant", "content": text])
                    }
                    textHistory.append([
                        "role": "user",
                        "content": "No valid action was parsed from your previous response. Do not stop yet — reply with ONE concrete action (e.g. open(\"App\"), open(\"Terminal\"), key(\"cmd+space\"), click(x,y), type(\"text\",1), overview(), or done(\"summary\") only after the goal is visually complete).",
                    ])
                    trace.append(StepTraceEntry(
                        step: step,
                        bankUsed: kvBank,
                        effortUsed: reasoningEffort,
                        actionDescription: "Retrying unparsed response…",
                        q435bTiming: chatResp.timing,
                        sparkScoreTiming: assessment?.timing,
                        note: rawPreview.isEmpty ? "(empty response — escalating to Bank 1)" : rawPreview
                    ))
                    continue
                }
                let summary = text.isEmpty ? "Stopped after repeated empty responses from model." : text
                appendLiveRunLog("EXIT step \(step) unparsed-limit: \(summary)")
                trace.append(StepTraceEntry(
                    step: step,
                    bankUsed: kvBank,
                    effortUsed: reasoningEffort,
                    actionDescription: "Response",
                    q435bTiming: chatResp.timing,
                    sparkScoreTiming: assessment?.timing,
                    goalProb: assessment?.goalAchievedProb,
                    note: summary
                ))
                phase = .failed(message: summary)
                return makeOutcome(steps: stepsExecuted)
            }
            consecutiveUnparsed = 0

            if usedCompactText {
                textHistory.append([
                    "role": "assistant",
                    "content": chatResp.content.trimmingCharacters(in: .whitespacesAndNewlines),
                ])
            } else {
                let assistantToolCallsPayload: [[String: Any]] = effectiveToolCalls.map { tc in
                    [
                        "id": tc.id,
                        "type": "function",
                        "function": [
                            "name": tc.name,
                            "arguments": tc.argumentsJSON,
                        ],
                    ]
                }
                textHistory.append([
                    "role": "assistant",
                    "content": chatResp.content,
                    "tool_calls": assistantToolCallsPayload,
                ])
            }

            // 4. Gate & execute tool calls, then event-driven settle on live SCStream!
            var preActionSeq = capturer.currentFrameSequence()
            var performedDesktopMutation = false
            var performedAppOrPageLoad = false

            for (tcIndex, tc) in effectiveToolCalls.enumerated() {
                if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

                guard let action = tc.toComputerAction() else {
                    consecutiveNoEffect += 1
                    appendLiveRunLog("step \(step) [INVALID-TOOL B\(kvBank):\(reasoningEffort)] \(tc.name) args=\(tc.argumentsJSON)")
                    if usedCompactText {
                        textHistory.append(["role": "user", "content": "Error: invalid arguments for \(tc.name) (\(tc.argumentsJSON)). Emit a valid tool call."])
                    } else {
                        textHistory.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": "Error: invalid arguments for tool \(tc.name) (\(tc.argumentsJSON)). Check parameter names and retry.",
                        ])
                    }
                    continue
                }

                if case let .done(summary) = action {
                    // Persistence guard: never give up on step 1 with zero actions taken or immediately
                    // after a failed action — nudge Q435B onto Bank 1 full-display to actually try!
                    let suspiciousPrematureDone = (stepsExecuted == 0 || !lastActionSucceeded)
                        && prematureDoneNudges < 2
                        && step < config.maxSteps
                    if suspiciousPrematureDone {
                        prematureDoneNudges += 1
                        consecutiveNoEffect += 2
                        forceOverviewNextStep = true
                        let nudge = stepsExecuted == 0
                            ? "You called done(\"\(summary)\") before taking any action. Keep trying — inspect the full screen and take concrete steps (open(\"App\"), open(\"Terminal\") for CLI tools like claude, key(\"cmd+space\") for Spotlight, click, or type). Only call done() once the goal is truly visible on screen."
                            : "The previous action failed, so the task is not finished yet. Adapt and try a different approach (Spotlight key(\"cmd+space\"), open(\"Terminal\"), overview(), or adjusted coordinates) instead of calling done()."
                        appendLiveRunLog("step \(step) [PERSIST-GUARD #\(prematureDoneNudges) B\(kvBank):\(reasoningEffort)] rejected premature done(\"\(summary)\")")
                        if usedCompactText {
                            textHistory.append(["role": "user", "content": nudge])
                        } else {
                            textHistory.append(["role": "tool", "tool_call_id": tc.id, "content": nudge])
                        }
                        trace.append(StepTraceEntry(
                            step: step,
                            bankUsed: kvBank,
                            effortUsed: reasoningEffort,
                            actionDescription: "Retrying (didn't give up)",
                            q435bTiming: chatResp.timing,
                            sparkScoreTiming: assessment?.timing,
                            note: nudge
                        ))
                        continue
                    }

                    // Evidence-backed Final-Answer Assessor via resident SparkScore (~140 ms once on done()):
                    // verifies that factual claims/prices in `summary` actually match the visible screenshot!
                    if config.enableDoneVerification,
                       capabilities.scorer,
                       doneVerificationRetries < 2,
                       step < config.maxSteps,
                       Self.shouldVerifyDoneSummary(goal: currentGoal, summary: summary) {
                        phase = .acting(step: step, description: "SparkScore verifying answer…")
                        if let vCheck = await verifyDoneWithSparkScore(
                            goal: currentGoal,
                            proposedSummary: summary,
                            frame: frame,
                            desktopContext: desktopCtx
                        ) {
                            lastSparkScoreTiming = vCheck.timing
                            if !vCheck.supported {
                                doneVerificationRetries += 1
                                consecutiveNoEffect += 2
                                forceBank1NextStep = true
                                let sPct = Int((vCheck.supportedProb * 100).rounded())
                                let aPct = Int((vCheck.answeredProb * 100).rounded())
                                let rejectMsg = "SparkScore visual verification rejected your proposed answer (\"\(summary)\") because it does not match what is visibly shown on the current screenshot (supported=\(sPct)%, answered=\(aPct)%). Re-read the screenshot carefully — call zoom(x,y,w,h) if text is small — and either keep searching or call done() reporting ONLY what is directly visible on screen."
                                appendLiveRunLog("step \(step) [DONE-VERIFY-REJECT #\(doneVerificationRetries) supported=\(sPct)% answered=\(aPct)%] \"\(summary)\"")
                                if usedCompactText {
                                    textHistory.append(["role": "user", "content": rejectMsg])
                                } else {
                                    textHistory.append(["role": "tool", "tool_call_id": tc.id, "content": rejectMsg])
                                }
                                trace.append(StepTraceEntry(
                                    step: step,
                                    bankUsed: kvBank,
                                    effortUsed: reasoningEffort,
                                    actionDescription: "SparkScore rejected ungrounded answer",
                                    q435bTiming: chatResp.timing,
                                    sparkScoreTiming: vCheck.timing,
                                    note: rejectMsg
                                ))
                                continue
                            } else {
                                let sPct = Int((vCheck.supportedProb * 100).rounded())
                                appendLiveRunLog("step \(step) [DONE-VERIFY-OK supported=\(sPct)%] \"\(summary)\"")
                            }
                        }
                    }

                    appendLiveRunLog("EXIT step \(step) done: \(summary)")
                    trace.append(StepTraceEntry(
                        step: step,
                        bankUsed: kvBank,
                        effortUsed: reasoningEffort,
                        actionDescription: action.shortDescription,
                        q435bTiming: chatResp.timing,
                        sparkScoreTiming: assessment?.timing,
                        goalProb: assessment?.goalAchievedProb,
                        note: summary
                    ))
                    phase = .completed(summary: summary)
                    if config.speakFeedback { onSpeak?(summary) }
                    return makeOutcome(steps: stepsExecuted)
                }

                if case let .askUser(question) = action {
                    appendLiveRunLog("EXIT step \(step) askUser: \(question)")
                    trace.append(StepTraceEntry(
                        step: step,
                        bankUsed: kvBank,
                        effortUsed: reasoningEffort,
                        actionDescription: action.shortDescription,
                        q435bTiming: chatResp.timing,
                        sparkScoreTiming: assessment?.timing,
                        goalProb: assessment?.goalAchievedProb,
                        note: question
                    ))
                    phase = .needsUserInput(question: question)
                    if config.speakFeedback { onSpeak?(question) }
                    return makeOutcome(steps: stepsExecuted)
                }

                let verdict = await evaluateSafetyGate(
                    goal: currentGoal,
                    action: action,
                    desktopContext: desktopCtx
                )
                lastSafetyVerdict = verdict
                if let vt = verdict?.timing, vt.engineMs > 0 {
                    lastSparkScoreTiming = vt
                }

                let effectiveConfirmThreshold = config.speedMode == .careful
                    ? min(config.confirmThreshold, 0.40)
                    : config.confirmThreshold

                if let verdict, verdict.requiresConfirmation(threshold: effectiveConfirmThreshold) {
                    let reason = verdict.localHardBlockReason
                        ?? "SparkScore flagged \(verdict.riskLevel) risk (confirm \(Int((verdict.needsConfirmProb * 100).rounded()))%)."
                    let prompt = ConfirmationPrompt(action: action, verdict: verdict, reason: reason)
                    let approved = await requestUserConfirmation(prompt)
                    if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }
                    if !approved {
                        trace.append(StepTraceEntry(
                            step: step,
                            bankUsed: kvBank,
                            effortUsed: reasoningEffort,
                            actionDescription: "Blocked: \(action.shortDescription)",
                            q435bTiming: chatResp.timing,
                            sparkScoreTiming: verdict.timing,
                            safetyRisk: verdict.riskLevel,
                            note: "User declined confirmation."
                        ))
                        phase = .pausedByUser(reason: "Action declined")
                        return makeOutcome(steps: stepsExecuted)
                    }
                }

                // Loop breaker: catch BOTH 1-step repeats (`A, A`) AND 2-step ping-pong cycles (`A, B, A, B`).
                // Escalate cleanly to Bank 1 careful reasoning WITHOUT baiting the model to hallucinate `done()`.
                let actionSig = action.shortDescription
                recentActionSignatures.append(actionSig)
                if recentActionSignatures.count > 10 {
                    recentActionSignatures.removeFirst(recentActionSignatures.count - 10)
                }
                let consecutiveSame = Self.trailingRepeatCount(recentActionSignatures)
                let isTwoStepCycle: Bool = {
                    let n = recentActionSignatures.count
                    guard n >= 4 else { return false }
                    return recentActionSignatures[n - 1] == recentActionSignatures[n - 3]
                        && recentActionSignatures[n - 2] == recentActionSignatures[n - 4]
                        && recentActionSignatures[n - 1] != recentActionSignatures[n - 2]
                }()
                let isIdempotentOpen: Bool = {
                    switch action {
                    case .openURL, .openApp: return true
                    default: return false
                    }
                }()
                let isScroll: Bool = {
                    if case .scroll = action { return true }
                    return false
                }()
                let repeatLimit = isIdempotentOpen ? 2 : (isScroll ? 5 : 3)
                if consecutiveSame >= repeatLimit || isTwoStepCycle {
                    consecutiveNoEffect += 2
                    forceBank1NextStep = true
                    let loopMsg = isTwoStepCycle
                        ? "Skipped oscillating loop (\(actionSig)). Read the CURRENT screenshot carefully from top to bottom: if the page already shows 0 matching results or only unrelated accessories, report what is actually visible honestly in done(text); otherwise take a genuinely different action (do NOT repeat earlier clicks or make up facts)."
                        : "Skipped repeated action (\(actionSig)) — already executed. Read the CURRENT screenshot carefully: take a genuinely different action, or if the requested item is clearly visible (or clearly absent/0 results on screen), report ONLY what is actually shown on screen in done(text)."
                    appendLiveRunLog("step \(step) [\(frame.width)x\(frame.height) B\(kvBank):\(reasoningEffort)] LOOP-GUARD \(loopMsg)")
                    if usedCompactText {
                        textHistory.append(["role": "user", "content": loopMsg])
                    } else {
                        textHistory.append(["role": "tool", "tool_call_id": tc.id, "content": loopMsg])
                    }
                    trace.append(StepTraceEntry(
                        step: step,
                        bankUsed: kvBank,
                        effortUsed: reasoningEffort,
                        actionDescription: "Skipped repeat: \(actionSig)",
                        q435bTiming: chatResp.timing,
                        sparkScoreTiming: assessment?.timing,
                        note: loopMsg
                    ))
                    continue
                }

                // State-Bound Input Freshness Guard (~0.05 ms):
                // Before firing a coordinate- or focus-sensitive CGEvent on the first action of a turn,
                // verify the active app/window (and screen luma for clicks/drags) didn't shift while
                // the model was thinking. If stale, abort BEFORE clicking so we never hit a wrong tab/window!
                if tcIndex == 0 && config.enableFreshnessGuard && consecutiveStaleAborts < 2 {
                    let isCoordInput: Bool = {
                        switch action {
                        case .click, .drag, .scroll: return true
                        default: return false
                        }
                    }()
                    let isFocusInput: Bool = {
                        switch action {
                        case .typeText, .hotkey: return true
                        default: return false
                        }
                    }()
                    if isCoordInput || isFocusInput {
                        let liveState = capturer.captureWindowStateToken()
                        if let stale = preInferenceState.staleReason(
                            comparedTo: liveState,
                            checkLuma: isCoordInput
                        ) {
                            consecutiveStaleAborts += 1
                            let abortMsg = "Aborted stale \(action.shortDescription) before firing because \(stale). Re-capturing fresh frame now."
                            appendLiveRunLog("step \(step) [FRESHNESS-ABORT #\(consecutiveStaleAborts)] \(abortMsg)")
                            if usedCompactText {
                                textHistory.append(["role": "user", "content": abortMsg])
                            } else {
                                textHistory.append(["role": "tool", "tool_call_id": tc.id, "content": abortMsg])
                            }
                            trace.append(StepTraceEntry(
                                step: step,
                                bankUsed: kvBank,
                                effortUsed: reasoningEffort,
                                actionDescription: "Aborted stale: \(action.shortDescription)",
                                q435bTiming: chatResp.timing,
                                sparkScoreTiming: assessment?.timing,
                                note: abortMsg
                            ))
                            break
                        }
                    }
                }
                consecutiveStaleAborts = 0

                preActionSeq = capturer.currentFrameSequence()
                phase = .acting(step: step, description: action.shortDescription)
                if case .overview = action {
                    forceOverviewNextStep = true
                }
                if case let .zoom(zx, zy, zw, zh) = action {
                    pendingZoomRect = Self.computeRetinaZoomRect(
                        x: zx,
                        y: zy,
                        width: zw,
                        height: zh,
                        captureBounds: frame.displayBounds,
                        fullDisplayBounds: frame.fullDisplayBounds
                    )
                }
                let resultText: String
                if case let .openURL(rawURL) = action,
                   !config.dryRun,
                   config.enableCDPBridge,
                   let cdp = cdpBridge,
                   CDPBrowserBridge.isChromiumApp(desktopCtx.frontmostApp),
                   await cdp.navigateActiveTab(url: rawURL, preferredTitle: desktopCtx.windowTitle) {
                    resultText = "Navigated active browser tab via CDP to \(rawURL)"
                } else {
                    resultText = await performActionWithOverlay(
                        action,
                        captureBounds: frame.displayBounds,
                        fullDisplayBounds: frame.fullDisplayBounds
                    )
                }
                let viewTag = frame.isFoveated
                    ? "FOVEA:\(frame.focusedAppName.isEmpty ? "win" : frame.focusedAppName)"
                    : "FULL"
                let scMs = Int((assessment?.timing.engineMs ?? 0).rounded())
                let doneStr = assessment.map { String(format: "%.2f", $0.goalAchievedProb) } ?? "-"
                let effStr = assessment.map { String(format: "%.2f", $0.actionEffectProb) } ?? "-"
                let tpsStr = String(format: "%.1f", chatResp.timing.tokPerSec)
                appendLiveRunLog(
                    "step \(step) [\(viewTag) \(frame.width)x\(frame.height) B\(kvBank):\(reasoningEffort) \(tpsStr) tok/s | sc=\(scMs)ms done=\(doneStr) eff=\(effStr)] \(action.shortDescription) -> \(resultText)"
                )
                stepsExecuted += 1
                lastActionDesc = action.shortDescription
                let actionErrored = resultText.hasPrefix("Error")
                lastActionSucceeded = !actionErrored
                lastActionWasObservational = action.isPurelyObservationalOrControl
                if actionErrored {
                    consecutiveNoEffect += 1
                    forceOverviewNextStep = true
                }
                if !action.isPurelyObservationalOrControl && !actionErrored {
                    performedDesktopMutation = true
                    switch action {
                    case .openApp, .openURL:
                        performedAppOrPageLoad = true
                    default:
                        break
                    }
                }
                takeoverMonitor?.resetMouseAnchor()

                if usedCompactText {
                    textHistory.append([
                        "role": "user",
                        "content": "Result: \(resultText)",
                    ])
                } else {
                    textHistory.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "content": resultText,
                    ])
                }

                trace.append(StepTraceEntry(
                    step: step,
                    bankUsed: kvBank,
                    effortUsed: reasoningEffort,
                    actionDescription: action.shortDescription,
                    q435bTiming: chatResp.timing,
                    sparkScoreTiming: verdict?.timing ?? assessment?.timing,
                    safetyRisk: verdict?.riskLevel,
                    goalProb: assessment?.goalAchievedProb,
                    note: resultText
                ))
            }

            if textHistory.count > 32 {
                textHistory = Array(textHistory.suffix(24))
            }

            // Event-driven UI settle: quick ~30–150 ms for clicks/typing, slightly longer for page/app loads.
            if performedDesktopMutation && !config.dryRun {
                _ = await capturer.waitForVisualChange(
                    afterSequence: preActionSeq,
                    minDelta: 0.003,
                    settleMs: performedAppOrPageLoad ? 140 : 30,
                    timeoutMs: performedAppOrPageLoad ? 700 : 150
                )
            }
        }

        appendLiveRunLog("EXIT step-limit (\(config.maxSteps) steps)")
        phase = .completed(summary: "Reached step limit (\(config.maxSteps) steps).")
        return makeOutcome(steps: stepsExecuted)
    }

    public func handlePartialSpeech(_ partial: String) {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.enableEarlyStart,
              capabilities.scorer,
              capabilities.llm,
              !phase.isRunning,
              !earlyStartInFlight,
              trimmed != lastEarlyStartProbeText else {
            return
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= 4 else { return }

        lastEarlyStartProbeText = trimmed
        earlyStartInFlight = true
        let payload = SystemPrompts.earlyStartPayload(partialTranscript: trimmed)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.earlyStartInFlight = false }
            do {
                let resp = try await self.backend.scoreSystemOne(
                    state: payload.state,
                    knowledge: nil,
                    images: [],
                    remember: false,
                    priority: "pause",
                    questions: payload.questions
                )
                self.lastSparkScoreTiming = resp.timing
                let ready = resp.noul("intent_ready")
                let destructive = resp.noul("likely_destructive")
                if ready >= 0.78 && destructive < 0.25 && !self.phase.isRunning {
                    self.startGoal(trimmed)
                }
            } catch {
                // Opportunistic early-start failure is silent.
            }
        }
    }

    public func injectLiveRedirect(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if phase.isRunning {
            currentGoal = "\(currentGoal) (Updated instruction: \(trimmed))"
            pendingUserRedirect = trimmed
        } else {
            startGoal(trimmed)
        }
    }

    public func pauseForHumanTakeover(reason: String = "Stopped by user") {
        resolvePendingConfirmation(approved: false)
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        activeFocusBounds = nil
        activeFocusAppName = ""
        appendLiveRunLog("EXIT pausedByUser(\(reason))")
        phase = .pausedByUser(reason: reason)
        let b = backend
        Task.detached {
            await b.interruptQ435b()
        }
    }

    public func stopAndReset() {
        resolvePendingConfirmation(approved: false)
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        activeFocusBounds = nil
        activeFocusAppName = ""
        pendingUserRedirect = nil
        streamingPreview = ""
        phase = .idle
        let b = backend
        Task.detached {
            await b.interruptQ435b()
        }
    }

    public func disconnect() {
        stopAndReset()
        if let hub = backend as? any FastHubBackend {
            hub.disconnect()
        }
        isConnected = false
    }

    public func clearAnnotations() {
        activeAnnotations.removeAll()
    }

    public func resolvePendingConfirmation(approved: Bool) {
        if let cont = pendingConfirmation {
            pendingConfirmation = nil
            cont.resume(returning: approved)
        }
    }

    // MARK: - Internal Helpers

    private func parseAssessment(from s1: SystemOneResponse) -> ScreenAssessment {
        ScreenAssessment(
            goalAchievedProb: s1.noul("goal_achieved"),
            actionEffectProb: s1.noul("action_took_effect"),
            blocker: s1.choice("screen_blocker").isEmpty ? "none" : s1.choice("screen_blocker"),
            blockerConfidence: s1.answers["screen_blocker"]?.confidence ?? 0,
            route: s1.choice("next_route").isEmpty ? "act_fast" : s1.choice("next_route"),
            routeConfidence: s1.answers["next_route"]?.confidence ?? 0,
            timing: s1.timing
        )
    }

    public func selectQ435bBoard(
        assessment: ScreenAssessment?,
        consecutiveNoEffect: Int
    ) -> (kvBank: Int, reasoningEffort: String) {
        switch config.speedMode {
        case .careful:
            return (1, "low")
        case .balanced:
            if assessment?.route == "act_careful"
                || assessment?.blocker == "error_banner"
                || assessment?.blocker == "modal_dialog"
                || consecutiveNoEffect >= 1 {
                return (1, "low")
            }
            return (assignedPrimaryBank, "off")
        case .turbo:
            if (assessment?.route == "act_careful" && (assessment?.routeConfidence ?? 0) >= 0.65)
                || consecutiveNoEffect >= 1 {
                return (1, "low")
            }
            return (assignedPrimaryBank, "off")
        }
    }

    private func evaluateSafetyGate(
        goal: String,
        action: ComputerAction,
        desktopContext: DesktopContext
    ) async -> SafetyVerdict? {
        if let hardReason = SafetyPolicy.localHardStopReason(for: action, context: desktopContext) {
            return SafetyVerdict(
                riskLevel: "forbidden",
                riskScore: 1.0,
                needsConfirmProb: 1.0,
                matchesGoalProb: 0.0,
                localHardBlockReason: hardReason
            )
        }

        guard config.enableSafetyGate,
              capabilities.scorer,
              SafetyPolicy.needsModelSafetyGate(for: action, context: desktopContext, speedMode: config.speedMode) else {
            return nil
        }

        let gate = SystemPrompts.safetyGatePayload(
            goal: goal,
            action: action,
            desktopContext: desktopContext
        )
        let knowledge = SafetyPolicy.knowledgePackText(customAppendix: config.customSafetyPolicy)
        do {
            let resp = try await backend.scoreSystemOne(
                state: gate.state,
                knowledge: knowledge,
                images: [],
                remember: false,
                priority: "pause",
                questions: gate.questions
            )
            let riskAns = resp.answers["risk"]
            let riskScore = riskAns?.score ?? 0.0
            let riskLevel = dominantRiskLevel(from: riskAns?.probabilities ?? [:], score: riskScore)
            return SafetyVerdict(
                riskLevel: riskLevel,
                riskScore: riskScore,
                needsConfirmProb: resp.noul("needs_confirm"),
                matchesGoalProb: resp.noul("matches_goal"),
                localHardBlockReason: nil,
                timing: resp.timing
            )
        } catch {
            return nil
        }
    }

    private func dominantRiskLevel(from probs: [String: Double], score: Double) -> String {
        let levels = ["safe", "caution", "destructive", "forbidden"]
        if !probs.isEmpty {
            if let best = probs.max(by: { $0.value < $1.value })?.key {
                if let idx = Int(best), idx >= 0 && idx < levels.count {
                    return levels[idx]
                }
                if levels.contains(best) {
                    return best
                }
            }
        }
        if score >= 0.80 { return "forbidden" }
        if score >= 0.55 { return "destructive" }
        if score >= 0.25 { return "caution" }
        return "safe"
    }

    private func requestUserConfirmation(_ prompt: ConfirmationPrompt) async -> Bool {
        phase = .awaitingConfirmation(prompt)
        if let handler = externalConfirmationHandler {
            return await handler(prompt)
        }
        return await withCheckedContinuation { cont in
            self.pendingConfirmation = cont
        }
    }

    private func performActionWithOverlay(
        _ action: ComputerAction,
        captureBounds: CGRect,
        fullDisplayBounds: CGRect
    ) async -> String {
        switch action {
        case let .annotate(x, y, width, height, label, style):
            // Project foveated coordinates back to full-display normalized [0..1000] so annotations
            // stay anchored on screen even after zooming out.
            let displayRect = CoordinateMapper.normalizedCenterRectToDisplayRect(
                x: Double(x),
                y: Double(y),
                width: Double(width),
                height: Double(height),
                displayBounds: captureBounds
            )
            let centerNorm = CoordinateMapper.displayPointToNormalized(
                point: CGPoint(x: displayRect.midX, y: displayRect.midY),
                displayBounds: fullDisplayBounds
            )
            let normW = fullDisplayBounds.width > 0 ? (displayRect.width / fullDisplayBounds.width) * 1000.0 : Double(width)
            let normH = fullDisplayBounds.height > 0 ? (displayRect.height / fullDisplayBounds.height) * 1000.0 : Double(height)
            let ann = ScreenAnnotation(
                x: Double(centerNorm.x),
                y: Double(centerNorm.y),
                width: normW,
                height: normH,
                label: label,
                style: style
            )
            activeAnnotations.append(ann)
            return "Drew \(style.rawValue) annotation \"\(label)\" at (\(x), \(y))"

        case .clearAnnotations:
            activeAnnotations.removeAll()
            return "Cleared all screen annotations"

        case .overview:
            return "Zoomed out to full display for next frame"

        case let .zoom(x, y, w, h):
            return "Zooming into (\(x), \(y)) \(w)x\(h) at native Retina resolution on next frame"

        case let .speak(text):
            if config.speakFeedback { onSpeak?(text) }
            return "Spoke status: \(text)"

        case let .click(x, y, _, _, label):
            let pt = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(x), y: Double(y), displayBounds: captureBounds
            )
            emitClickRipple(at: pt, label: label)
            do {
                return try await actuator.execute(action: action, displayBounds: captureBounds, dryRun: config.dryRun)
            } catch {
                return "Error executing click: \(error.localizedDescription)"
            }

        default:
            do {
                return try await actuator.execute(action: action, displayBounds: captureBounds, dryRun: config.dryRun)
            } catch {
                return "Error executing \(action.shortDescription): \(error.localizedDescription)"
            }
        }
    }

    private struct DoneVerificationResult {
        let supported: Bool
        let supportedProb: Double
        let answeredProb: Double
        let timing: SparkScoreTiming
    }

    private func verifyDoneWithSparkScore(
        goal: String,
        proposedSummary: String,
        frame: CapturedFrame,
        desktopContext: DesktopContext
    ) async -> DoneVerificationResult? {
        let payload = SystemPrompts.doneVerificationPayload(
            goal: goal,
            proposedSummary: proposedSummary,
            desktopContext: desktopContext
        )
        do {
            let resp = try await backend.scoreSystemOne(
                state: payload.state,
                knowledge: nil,
                images: [frame.dataURL],
                remember: false,
                priority: nil,
                questions: payload.questions
            )
            // Fail open if a mock/non-supporting scorer returns empty answers.
            guard resp.answers["supported_by_screen"] != nil else { return nil }
            let sup = resp.noul("supported_by_screen")
            let ans = resp.answers["goal_answered"] != nil ? resp.noul("goal_answered") : 1.0
            return DoneVerificationResult(
                supported: sup >= 0.65 && ans >= 0.55,
                supportedProb: sup,
                answeredProb: ans,
                timing: resp.timing
            )
        } catch {
            return nil
        }
    }

    /// Returns true when a proposed `done(summary)` makes factual/numeric claims or answers a lookup
    /// goal (worth a single ~140 ms SparkScore visual check to block hallucinations), and false for
    /// simple imperative actions like "Open Safari" so they stay 0 ms overhead.
    public nonisolated static func shouldVerifyDoneSummary(goal: String, summary: String) -> Bool {
        if summary.contains("$") || summary.contains(where: \.isNumber) {
            return true
        }
        let g = goal.lowercased()
        let lookupTerms = [
            "find ", "price", "how much", "cost", "what is", "what's", "whats",
            "check ", "search ", "look up", "lookup", "status", "read ",
            "tell me", "verify ", "count ", "list ", "compare ",
        ]
        return lookupTerms.contains { g.contains($0) }
    }

    /// Computes a clamped global display rectangle for native Retina `zoom(x, y, width, height)`.
    public nonisolated static func computeRetinaZoomRect(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        captureBounds: CGRect,
        fullDisplayBounds: CGRect
    ) -> CGRect {
        let raw = CoordinateMapper.normalizedCenterRectToDisplayRect(
            x: Double(x),
            y: Double(y),
            width: Double(width),
            height: Double(height),
            displayBounds: captureBounds
        )
        let w = min(fullDisplayBounds.width, max(220.0, raw.width))
        let h = min(fullDisplayBounds.height, max(160.0, raw.height))
        var ox = raw.midX - w * 0.5
        var oy = raw.midY - h * 0.5
        ox = min(max(ox, fullDisplayBounds.minX), max(fullDisplayBounds.minX, fullDisplayBounds.maxX - w))
        oy = min(max(oy, fullDisplayBounds.minY), max(fullDisplayBounds.minY, fullDisplayBounds.maxY - h))
        return CGRect(x: ox, y: oy, width: w, height: h).integral
    }

    private nonisolated static func trailingRepeatCount(_ items: [String]) -> Int {
        guard let last = items.last else { return 0 }
        var count = 0
        for item in items.reversed() {
            if item == last { count += 1 } else { break }
        }
        return count
    }

    public nonisolated static func goalLikelyTargetsDifferentApp(goal: String, frontmostApp: String) -> Bool {
        let g = goal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let app = frontmostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !app.isEmpty else { return false }
        let launchPrefixes = ["open ", "launch ", "switch to ", "start "]
        guard launchPrefixes.contains(where: { g.hasPrefix($0) }) else { return false }
        if g.contains(app) { return false }
        // If user says "open a browser" and a browser is already frontmost, keep fovea active.
        let browsers = ["safari", "chrome", "google chrome", "arc", "firefox", "brave", "edge"]
        if g.contains("browser") && browsers.contains(where: { app.contains($0) }) {
            return false
        }
        return true
    }

    private func emitClickRipple(at point: CGPoint, label: String) {
        let ripple = ClickRipple(displayPoint: point, label: label)
        activeRipples.append(ripple)
        let rid = ripple.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            self?.activeRipples.removeAll { $0.id == rid }
        }
    }

    private func makeOutcome(steps: Int) -> DiveRunOutcome {
        DiveRunOutcome(
            goal: currentGoal,
            finalPhase: phase,
            stepsExecuted: steps,
            trace: trace,
            annotations: activeAnnotations
        )
    }

    private static var liveRunLogURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TripleLindy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("last-run.log")
    }

    private static var rollingRunLogURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TripleLindy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("runs.log")
    }

    private func resetLiveRunLog(goal: String) {
        let header = "=== TripleLindy run (\(ISO8601DateFormatter().string(from: Date()))) ===\nGoal: \(goal)\n"
        try? header.data(using: .utf8)?.write(to: Self.liveRunLogURL, options: .atomic)
        appendLineToFile(header, url: Self.rollingRunLogURL)
    }

    private func appendLiveRunLog(_ line: String) {
        let payload = line + "\n"
        appendLineToFile(payload, url: Self.liveRunLogURL)
        appendLineToFile(payload, url: Self.rollingRunLogURL)
    }

    private func appendLineToFile(_ text: String, url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
