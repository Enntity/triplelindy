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
/// - Board 1: SparkScore (`d3-ultra` 27B + ViT) — live vision watch, safety Knowledge Pack gate,
///   early-start readiness, and fast/careful routing (~107–218 ms, zero generated tokens).
/// - Board 2: Q435B Bank 0 (`Qwen4-35B-A3B` + DFlash2 + ViT, `reasoning_effort="off"`) — hot reflex
///   KV prefix cache (Slot 0 + Slot 1) at 86–150 tok/s.
/// - Board 3: Q435B Bank 1 (`Qwen4-35B-A3B`, `reasoning_effort="low"`) — dedicated careful-reasoning
///   bank escalated only when SparkScore flags a complex/recovery screen, never evicting Bank 0.
@MainActor
public final class TripleLindyEngine: ObservableObject {
    @Published public var config: TripleLindyConfig
    @Published public private(set) var phase: DivePhase = .idle
    @Published public private(set) var capabilities: GlitterCapabilities = GlitterCapabilities()
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var currentGoal: String = ""
    @Published public private(set) var lastQ435bTiming: Q435bTiming?
    @Published public private(set) var lastSparkScoreTiming: SparkScoreTiming?
    @Published public private(set) var lastAssessment: ScreenAssessment?
    @Published public private(set) var lastSafetyVerdict: SafetyVerdict?
    @Published public private(set) var trace: [StepTraceEntry] = []
    @Published public private(set) var activeAnnotations: [ScreenAnnotation] = []
    @Published public private(set) var activeRipples: [ClickRipple] = []
    @Published public private(set) var activeDisplayBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    @Published public private(set) var streamingPreview: String = ""

    private var backend: any GlitterBackend
    private let capturer: any ScreenCapturer
    private let contextProvider: any DesktopContextProvider
    private let actuator: any DesktopActuator
    private let takeoverMonitor: TakeoverMonitor?
    private let onSpeak: (@MainActor (String) -> Void)?
    private let externalConfirmationHandler: ConfirmationHandler?

    private var activeTask: Task<DiveRunOutcome, Never>?
    private var pendingConfirmation: CheckedContinuation<Bool, Never>?
    private var pendingUserRedirect: String?
    private var lastEarlyStartProbeText: String = ""
    private var earlyStartInFlight: Bool = false
    private var bank0Warmed: Bool = false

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
        self.backend = backend ?? GlitterClient(config: config)
        self.capturer = capturer ?? MacScreenCapture()
        self.contextProvider = contextProvider ?? MacAccessibilityInspector()
        self.actuator = actuator ?? MacActuator()
        self.takeoverMonitor = enableTakeoverMonitor
            ? TakeoverMonitor(thresholdPx: config.takeoverMouseThresholdPx)
            : nil
        self.externalConfirmationHandler = externalConfirmationHandler
        self.onSpeak = onSpeak
    }

    /// Updates runtime config and rebuilds the default Glitter HTTP client.
    public func updateConfig(_ newConfig: TripleLindyConfig) {
        self.config = newConfig
        self.backend = GlitterClient(config: newConfig)
        self.bank0Warmed = false
    }

    /// Checks Glitter `/health` for `sparkscore` + `q435b` and pre-warms Q435B Bank 0 (Slot 0).
    @discardableResult
    public func connectAndWarm() async throws -> GlitterCapabilities {
        phase = .warming
        let caps = try await backend.checkHealth()
        capabilities = caps
        isConnected = caps.llm || caps.scorer

        if caps.llm {
            let warmTiming = try await backend.warmQ435b(
                messages: SystemPrompts.warmMessages(),
                tools: SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: 0
            )
            lastQ435bTiming = warmTiming
            bank0Warmed = true
        }
        if case .warming = phase {
            phase = .idle
        }
        return caps
    }

    /// Launches a goal asynchronously in the background (GUI entry point).
    public func startGoal(_ goal: String) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // If already acting, treat the new utterance as a live mid-task redirect!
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

    /// Runs a goal to completion and returns the full `DiveRunOutcome` (CLI & test entry point).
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

        // Ensure we have capability info and a warm Bank 0 before step 1.
        if !isConnected {
            do {
                _ = try await connectAndWarm()
            } catch {
                phase = .failed(message: "Cannot reach Glitter at \(config.effectiveQ435bURL.absoluteString): \(error.localizedDescription)")
                return makeOutcome(steps: 0)
            }
        } else if !bank0Warmed && capabilities.llm {
            if let wt = try? await backend.warmQ435b(
                messages: SystemPrompts.warmMessages(),
                tools: SystemPrompts.q435bTools,
                reasoningEffort: "off",
                kvBank: 0
            ) {
                lastQ435bTiming = wt
                bank0Warmed = true
            }
        }

        guard capabilities.llm else {
            phase = .failed(message: GlitterError.sparkleUnavailable("q435b (sparkqwen)").localizedDescription)
            return makeOutcome(steps: 0)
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
        }

        var textHistory: [[String: Any]] = []
        var lastActionDesc: String? = nil
        var consecutiveNoEffect = 0
        var consecutiveLoadingWaits = 0
        var stepsExecuted = 0

        for step in 1...max(1, config.maxSteps) {
            if Task.isCancelled {
                if case .pausedByUser = phase {} else {
                    phase = .pausedByUser(reason: "Cancelled")
                }
                return makeOutcome(steps: stepsExecuted)
            }

            phase = .acting(step: step, description: "Looking at screen…")

            // 1. Capture display (32-aligned JPEG, excludes TripleLindy HUD) + read AX tree.
            let frame: CapturedFrame
            do {
                frame = try await capturer.captureActiveDisplay(
                    maxWidth: config.maxCaptureWidth,
                    jpegQuality: config.jpegQuality
                )
            } catch {
                phase = .failed(message: error.localizedDescription)
                return makeOutcome(steps: stepsExecuted)
            }
            activeDisplayBounds = frame.displayBounds
            let desktopCtx = await contextProvider.inspect(displayBounds: frame.displayBounds)

            if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

            // 2. Board 1 — SparkScore System-1 Vision Watch (`d3-ultra` + ViT, `remember: false`).
            var assessment: ScreenAssessment? = nil
            if config.enableVisionWatch && capabilities.scorer {
                phase = .acting(step: step, description: "SparkScore watching…")
                let watch = SystemPrompts.screenWatchPayload(
                    goal: currentGoal,
                    lastAction: lastActionDesc,
                    desktopContext: desktopCtx
                )
                do {
                    let s1 = try await backend.scoreSystemOne(
                        state: watch.state,
                        knowledge: nil,
                        images: [frame.dataURL],
                        remember: false,
                        priority: nil,
                        questions: watch.questions
                    )
                    let parsed = ScreenAssessment(
                        goalAchievedProb: s1.noul("goal_achieved"),
                        actionEffectProb: s1.noul("action_took_effect"),
                        blocker: s1.choice("screen_blocker").isEmpty ? "none" : s1.choice("screen_blocker"),
                        blockerConfidence: s1.answers["screen_blocker"]?.confidence ?? 0,
                        route: s1.choice("next_route").isEmpty ? "act_fast" : s1.choice("next_route"),
                        routeConfidence: s1.answers["next_route"]?.confidence ?? 0,
                        timing: s1.timing
                    )
                    assessment = parsed
                    lastAssessment = parsed
                    lastSparkScoreTiming = s1.timing

                    // Immediate human handoff on auth prompts or CAPTCHA/bot gates!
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

                    // SparkScore instant completion check after at least one action!
                    if step > 1 && (parsed.goalAchievedProb >= config.goalDoneThreshold
                        || (parsed.route == "done" && parsed.goalAchievedProb >= 0.72)) {
                        let summary = "Goal verified complete on screen (SparkScore \(Int((parsed.goalAchievedProb * 100).rounded()))%)."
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

                    // Brief wait when screen is visibly loading instead of clicking prematurely.
                    if step > 1 && parsed.blocker == "loading" && parsed.blockerConfidence >= 0.70 && consecutiveLoadingWaits < 2 {
                        consecutiveLoadingWaits += 1
                        phase = .acting(step: step, description: "Waiting for screen to finish loading…")
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    consecutiveLoadingWaits = 0

                    if step > 1 && parsed.actionEffectProb < 0.35 {
                        consecutiveNoEffect += 1
                    } else {
                        consecutiveNoEffect = 0
                    }
                } catch GlitterError.gpuBusy {
                    // Non-fatal: proceed straight to Q435B if GPU was temporarily busy.
                } catch {
                    // Log SparkScore hiccup in trace, keep going with Q435B so a single pass never blocks the user.
                    trace.append(StepTraceEntry(
                        step: step,
                        actionDescription: "SparkScore watch skipped",
                        note: error.localizedDescription
                    ))
                }
            }

            if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

            // 3. Board 2 vs Board 3 — choose Q435B KV Bank without thrashing Bank 0's prefix cache!
            let (kvBank, reasoningEffort) = selectQ435bBoard(
                assessment: assessment,
                consecutiveNoEffect: consecutiveNoEffect
            )

            let redirectNote = pendingUserRedirect
            pendingUserRedirect = nil

            let messages = SystemPrompts.buildQ435bMessages(
                goal: currentGoal,
                textHistory: textHistory,
                currentFrame: frame,
                desktopContext: desktopCtx,
                assessment: assessment,
                stepNumber: step,
                pendingUserRedirect: redirectNote
            )

            let bankLabel = kvBank == 0 ? "Bank 0 reflex" : "Bank 1 careful"
            phase = .acting(step: step, description: "Q435B (\(bankLabel))…")
            streamingPreview = ""

            let chatResp: Q435bChatResponse
            do {
                chatResp = try await backend.chatQ435b(
                    messages: messages,
                    tools: SystemPrompts.q435bTools,
                    reasoningEffort: reasoningEffort,
                    kvBank: kvBank,
                    maxTokens: kvBank == 0 ? 192 : 512,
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
                if case .pausedByUser = phase {} else {
                    phase = .pausedByUser(reason: "Interrupted")
                }
                return makeOutcome(steps: stepsExecuted)
            } catch {
                if Task.isCancelled {
                    if case .pausedByUser = phase {} else {
                        phase = .pausedByUser(reason: "Interrupted")
                    }
                    return makeOutcome(steps: stepsExecuted)
                }
                phase = .failed(message: error.localizedDescription)
                return makeOutcome(steps: stepsExecuted)
            }

            lastQ435bTiming = chatResp.timing

            if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

            // If Q435B returned plain text and no tool calls, treat it as completion/response.
            if chatResp.toolCalls.isEmpty {
                let text = chatResp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = text.isEmpty ? "Completed." : text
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
                phase = .completed(summary: summary)
                if config.speakFeedback { onSpeak?(summary) }
                return makeOutcome(steps: stepsExecuted)
            }

            // Record compact text-only assistant tool-call turn in history (keeps Slot 1 cache intact!).
            let assistantToolCallsPayload: [[String: Any]] = chatResp.toolCalls.map { tc in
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

            // 4. Gate & execute each tool call emitted this turn.
            for tc in chatResp.toolCalls {
                if Task.isCancelled { return makeOutcome(steps: stepsExecuted) }

                guard let action = tc.toComputerAction() else {
                    textHistory.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "content": "Error: invalid arguments for tool \(tc.name)",
                    ])
                    continue
                }

                // Terminal control actions
                if case let .done(summary) = action {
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

                // Board 1 Safety Gate (Local hard-stop + SparkScore cached Knowledge Pack).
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

                // Execute action + update on-screen overlays / ripples.
                phase = .acting(step: step, description: action.shortDescription)
                let resultText = await performActionWithOverlay(action, displayBounds: frame.displayBounds)
                stepsExecuted += 1
                lastActionDesc = action.shortDescription
                takeoverMonitor?.resetMouseAnchor()

                textHistory.append([
                    "role": "tool",
                    "tool_call_id": tc.id,
                    "content": resultText,
                ])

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

                // If the user asked only to highlight/annotate something and SparkScore said `annotate_only`,
                // let Q435B finish cleanly on the next check (or if `annotate` was the sole goal).
            }

            // Keep rolling text history compact so Slot 1 stays fast and bounded.
            if textHistory.count > 32 {
                textHistory = Array(textHistory.suffix(24))
            }

            // Short settle pause so macOS apps finish painting before next ScreenCaptureKit frame.
            try? await Task.sleep(nanoseconds: 140_000_000)
        }

        phase = .completed(summary: "Reached step limit (\(config.maxSteps) steps).")
        return makeOutcome(steps: stepsExecuted)
    }

    /// Evaluates live partial voice speech via SparkScore (`priority: "pause"`) so TripleLindy can
    /// start navigating while the user is still speaking (Skydive-style early start!).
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
                // Opportunistic early-start failure is completely silent.
            }
        }
    }

    /// Injects a mid-task spoken or typed redirect into the running loop without losing history.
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

    /// Immediately pauses execution and cancels any in-flight Q435B SSE stream on Glitter.
    public func pauseForHumanTakeover(reason: String = "Stopped by user") {
        resolvePendingConfirmation(approved: false)
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        phase = .pausedByUser(reason: reason)
        let b = backend
        Task.detached {
            await b.interruptQ435b()
        }
    }

    /// Stops execution cleanly and resets back to idle.
    public func stopAndReset() {
        resolvePendingConfirmation(approved: false)
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        pendingUserRedirect = nil
        streamingPreview = ""
        phase = .idle
        let b = backend
        Task.detached {
            await b.interruptQ435b()
        }
    }

    public func clearAnnotations() {
        activeAnnotations.removeAll()
    }

    /// Resolves a pending SparkScore confirmation prompt from the floating pill UI.
    public func resolvePendingConfirmation(approved: Bool) {
        if let cont = pendingConfirmation {
            pendingConfirmation = nil
            cont.resume(returning: approved)
        }
    }

    // MARK: - Internal Helpers

    /// Selects Board 2 (`kv_bank = 0`, `reasoning_effort = "off"`) vs Board 3
    /// (`kv_bank = 1`, `reasoning_effort = "low"`) while keeping each bank's KV prefix immutable.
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
            return (0, "off")
        case .turbo:
            if (assessment?.route == "act_careful" && (assessment?.routeConfidence ?? 0) >= 0.65)
                || consecutiveNoEffect >= 2 {
                return (1, "low")
            }
            return (0, "off")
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
              !action.isReadOnlyOrNavigation else {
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
        displayBounds: CGRect
    ) async -> String {
        switch action {
        case let .annotate(x, y, width, height, label, style):
            let ann = ScreenAnnotation(
                x: Double(x),
                y: Double(y),
                width: Double(width),
                height: Double(height),
                label: label,
                style: style
            )
            activeAnnotations.append(ann)
            return "Drew \(style.rawValue) annotation \"\(label)\" at (\(x), \(y))"

        case .clearAnnotations:
            activeAnnotations.removeAll()
            return "Cleared all screen annotations"

        case let .speak(text):
            if config.speakFeedback { onSpeak?(text) }
            return "Spoke status: \(text)"

        case let .click(x, y, _, _, label):
            let pt = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(x), y: Double(y), displayBounds: displayBounds
            )
            emitClickRipple(at: pt, label: label)
            do {
                return try await actuator.execute(action: action, displayBounds: displayBounds, dryRun: config.dryRun)
            } catch {
                return "Error executing click: \(error.localizedDescription)"
            }

        default:
            do {
                return try await actuator.execute(action: action, displayBounds: displayBounds, dryRun: config.dryRun)
            } catch {
                return "Error executing \(action.shortDescription): \(error.localizedDescription)"
            }
        }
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
}
