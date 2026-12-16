// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import Foundation
import TripleLindyCore
import XCTest

private final class FakeCapturer: ScreenCapturer, @unchecked Sendable {
    func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
        CapturedFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1280,
            height: 800,
            displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
    }
}

private final class FakeContextProvider: DesktopContextProvider, @unchecked Sendable {
    var context = DesktopContext(
        frontmostApp: "Safari",
        windowTitle: "Docs",
        displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
        elements: [UIElementHint(role: "Button", title: "Search", normX: 500, normY: 120)]
    )

    func inspect(displayBounds: CGRect) async -> DesktopContext {
        context
    }
}

private final class FakeActuator: DesktopActuator, @unchecked Sendable {
    private let lock = NSLock()
    var executed: [ComputerAction] = []

    func execute(action: ComputerAction, displayBounds: CGRect, dryRun: Bool) async throws -> String {
        lock.withLock { executed.append(action) }
        return "Executed \(action.shortDescription)"
    }
}

private final class FakeGlitterBackend: GlitterBackend, @unchecked Sendable {
    private let lock = NSLock()
    var warmCount = 0
    var chatCalls: [(kvBank: Int, reasoningEffort: String)] = []
    var systemOneCalls: [(hasKnowledge: Bool, hasImages: Bool, priority: String?)] = []
    var interrupted = false

    var chatQueue: [Q435bChatResponse] = []
    var systemOneHandler: ((String, String?, [String], String?, [String: Any]) -> SystemOneResponse)?

    func checkHealth() async throws -> GlitterCapabilities {
        GlitterCapabilities(llm: true, scorer: true, device: "Mock GB10")
    }

    func warmQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int
    ) async throws -> Q435bTiming {
        lock.withLock { warmCount += 1 }
        return Q435bTiming(prefillMs: 42.0, kvBank: kvBank, promptTokens: 500, cachedTokens: 500, wallMs: 44.0)
    }

    func chatQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int,
        maxTokens: Int,
        toolChoice: String,
        stream: Bool,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> Q435bChatResponse {
        let next: Q435bChatResponse = lock.withLock {
            chatCalls.append((kvBank, reasoningEffort))
            return chatQueue.isEmpty
                ? Q435bChatResponse(toolCalls: [ParsedToolCall(id: "d", name: "done", argumentsJSON: #"{"text":"Done"}"#)])
                : chatQueue.removeFirst()
        }
        if let firstTool = next.toolCalls.first {
            onEvent?(.toolNameStarted(index: 0, name: firstTool.name))
        }
        return next
    }

    func interruptQ435b() async {
        lock.withLock { interrupted = true }
    }

    func scoreSystemOne(
        state: String,
        knowledge: String?,
        images: [String],
        remember: Bool,
        priority: String?,
        questions: [String: Any]
    ) async throws -> SystemOneResponse {
        let h = lock.withLock { () -> ((String, String?, [String], String?, [String: Any]) -> SystemOneResponse)? in
            systemOneCalls.append((knowledge != nil && !knowledge!.isEmpty, !images.isEmpty, priority))
            return systemOneHandler
        }
        if let h {
            return h(state, knowledge, images, priority, questions)
        }
        return SystemOneResponse(model: "sparkscore-d3", answers: [:], timing: SparkScoreTiming(engineMs: 110))
    }

    func transcribeAudio(wavData: Data) async throws -> String { "" }
    func synthesizeSpeech(text: String) async throws -> Data { Data() }
}

@MainActor
final class AgentLoopTests: XCTestCase {
    func testBank0ReflexAndSparkScoreInstantCompletionSkipsExtraQ435bCall() async {
        let backend = FakeGlitterBackend()
        let actuator = FakeActuator()
        var watchCount = 0

        backend.chatQueue = [
            Q435bChatResponse(
                toolCalls: [ParsedToolCall(id: "c1", name: "click", argumentsJSON: #"{"x":500,"y":120,"label":"Search"}"#)],
                timing: Q435bTiming(tokPerSec: 126.0, kvBank: 0, promptTokens: 900, cachedTokens: 600)
            ),
        ]

        backend.systemOneHandler = { _, knowledge, images, _, _ in
            if !images.isEmpty {
                watchCount += 1
                // In turbo mode Step 1 skips pre-action watch; first watch happens on Step 2 right after click!
                return SystemOneResponse(
                    model: "sparkscore-d3",
                    answers: [
                        "goal_achieved": SystemOneAnswer(type: "noul", noul: 0.94),
                        "action_took_effect": SystemOneAnswer(type: "noul", noul: 0.95),
                        "screen_blocker": SystemOneAnswer(type: "choice", choice: "none", confidence: 0.98),
                        "next_route": SystemOneAnswer(type: "choice", choice: "done", confidence: 0.95),
                    ],
                    timing: SparkScoreTiming(engineMs: 158)
                )
            }
            // Safety gate pass with Knowledge Pack
            XCTAssertNotNil(knowledge)
            return SystemOneResponse(
                model: "sparkscore-d3",
                answers: [
                    "risk": SystemOneAnswer(type: "score", score: 0.05, confidence: 0.94, probabilities: ["0": 0.94, "1": 0.06]),
                    "needs_confirm": SystemOneAnswer(type: "noul", noul: 0.04),
                    "matches_goal": SystemOneAnswer(type: "noul", noul: 0.97),
                ],
                timing: SparkScoreTiming(engineMs: 111, packStatus: "held")
            )
        }

        let engine = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .turbo, maxSteps: 5, allowSparkScoreAutoComplete: true),
            backend: backend,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuator,
            enableTakeoverMonitor: false
        )

        let outcome = await engine.runGoalAndWait("Click the Search button")

        XCTAssertEqual(backend.warmCount, 1)
        XCTAssertEqual(watchCount, 1, "Turbo Step-1 fast path skips redundant pre-action watch; Step-2 watch verifies completion")
        XCTAssertEqual(backend.chatCalls.count, 1, "SparkScore early-exit should avoid a second Q435B call")
        XCTAssertEqual(backend.chatCalls[0].kvBank, 0)
        XCTAssertEqual(backend.chatCalls[0].reasoningEffort, "off")
        XCTAssertEqual(actuator.executed.count, 1)
        if case .completed = outcome.finalPhase {} else {
            XCTFail("Expected completed phase, got \(outcome.finalPhase)")
        }
    }

    func testSparkScoreEscalatesComplexScreenToBank1WithoutEvictingBank0() async {
        let backend = FakeGlitterBackend()
        let actuator = FakeActuator()
        var stepWatch = 0

        backend.chatQueue = [
            Q435bChatResponse(
                toolCalls: [ParsedToolCall(id: "c1", name: "click", argumentsJSON: #"{"x":300,"y":400,"label":"Menu"}"#)],
                timing: Q435bTiming(tokPerSec: 94.0, kvBank: 1)
            ),
            Q435bChatResponse(
                toolCalls: [ParsedToolCall(id: "c2", name: "done", argumentsJSON: #"{"text":"Switched theme"}"#)],
                timing: Q435bTiming(tokPerSec: 132.0, kvBank: 0)
            ),
        ]

        backend.systemOneHandler = { _, _, images, _, _ in
            if !images.isEmpty {
                stepWatch += 1
                let route = (stepWatch == 1) ? "act_careful" : "act_fast"
                return SystemOneResponse(
                    model: "sparkscore-d3",
                    answers: [
                        "goal_achieved": SystemOneAnswer(type: "noul", noul: 0.10),
                        "action_took_effect": SystemOneAnswer(type: "noul", noul: 0.90),
                        "screen_blocker": SystemOneAnswer(type: "choice", choice: "none", confidence: 0.95),
                        "next_route": SystemOneAnswer(type: "choice", choice: route, confidence: 0.92),
                    ],
                    timing: SparkScoreTiming(engineMs: 160)
                )
            }
            return SystemOneResponse(
                model: "sparkscore-d3",
                answers: [
                    "risk": SystemOneAnswer(type: "score", score: 0.1, probabilities: ["0": 0.9]),
                    "needs_confirm": SystemOneAnswer(type: "noul", noul: 0.05),
                    "matches_goal": SystemOneAnswer(type: "noul", noul: 0.95),
                ],
                timing: SparkScoreTiming(engineMs: 112, packStatus: "held")
            )
        }

        let engine = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .balanced, maxSteps: 5),
            backend: backend,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuator,
            enableTakeoverMonitor: false
        )
        let outcome = await engine.runGoalAndWait("Switch app theme")
        XCTAssertEqual(backend.chatCalls.count, 2)
        XCTAssertEqual(backend.chatCalls[0].kvBank, 1)
        XCTAssertEqual(backend.chatCalls[0].reasoningEffort, "low")
        XCTAssertEqual(backend.chatCalls[1].kvBank, 0)
        XCTAssertEqual(backend.chatCalls[1].reasoningEffort, "off")
        XCTAssertEqual(outcome.finalPhase, .completed(summary: "Switched theme"))
    }

    func testSafetyGateBlocksWhenUserDeclinesAndExecutesWhenApproved() async {
        // Case A: User declines destructive action
        let backendDeny = FakeGlitterBackend()
        let actuatorDeny = FakeActuator()
        backendDeny.chatQueue = [
            Q435bChatResponse(toolCalls: [ParsedToolCall(id: "c1", name: "click", argumentsJSON: #"{"x":700,"y":200,"label":"Confirm Archive"}"#)]),
        ]
        backendDeny.systemOneHandler = { _, _, images, _, _ in
            if !images.isEmpty {
                return SystemOneResponse(
                    model: "sparkscore-d3",
                    answers: [
                        "goal_achieved": SystemOneAnswer(type: "noul", noul: 0.05),
                        "action_took_effect": SystemOneAnswer(type: "noul", noul: 0.9),
                        "screen_blocker": SystemOneAnswer(type: "choice", choice: "none", confidence: 0.95),
                        "next_route": SystemOneAnswer(type: "choice", choice: "act_fast", confidence: 0.95),
                    ],
                    timing: SparkScoreTiming(engineMs: 150)
                )
            }
            return SystemOneResponse(
                model: "sparkscore-d3",
                answers: [
                    "risk": SystemOneAnswer(type: "score", score: 0.85, probabilities: ["2": 0.85]),
                    "needs_confirm": SystemOneAnswer(type: "noul", noul: 0.91),
                    "matches_goal": SystemOneAnswer(type: "noul", noul: 0.9),
                ],
                timing: SparkScoreTiming(engineMs: 110, packStatus: "held")
            )
        }

        let engineDeny = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .turbo, maxSteps: 3),
            backend: backendDeny,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuatorDeny,
            enableTakeoverMonitor: false,
            externalConfirmationHandler: { _ in false }
        )
        let deniedOutcome = await engineDeny.runGoalAndWait("Archive messages")
        XCTAssertEqual(actuatorDeny.executed.count, 0, "Declined action must never execute")
        XCTAssertEqual(deniedOutcome.finalPhase, .pausedByUser(reason: "Action declined"))

        // Case B: User approves
        let backendApprove = FakeGlitterBackend()
        let actuatorApprove = FakeActuator()
        backendApprove.chatQueue = [
            Q435bChatResponse(toolCalls: [ParsedToolCall(id: "c1", name: "click", argumentsJSON: #"{"x":700,"y":200,"label":"Confirm Archive"}"#)]),
            Q435bChatResponse(toolCalls: [ParsedToolCall(id: "c2", name: "done", argumentsJSON: #"{"text":"Archived"}"#)]),
        ]
        backendApprove.systemOneHandler = backendDeny.systemOneHandler

        let engineApprove = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .turbo, maxSteps: 3),
            backend: backendApprove,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuatorApprove,
            enableTakeoverMonitor: false,
            externalConfirmationHandler: { _ in true }
        )
        let approvedOutcome = await engineApprove.runGoalAndWait("Archive messages")
        XCTAssertEqual(actuatorApprove.executed.count, 1)
        XCTAssertEqual(approvedOutcome.finalPhase, .completed(summary: "Archived"))
    }

    func testCaptchaBlockerHandsOffImmediatelyWithoutCallingQ435b() async {
        let backend = FakeGlitterBackend()
        let actuator = FakeActuator()
        backend.systemOneHandler = { _, _, _, _, _ in
            SystemOneResponse(
                model: "sparkscore-d3",
                answers: [
                    "goal_achieved": SystemOneAnswer(type: "noul", noul: 0.01),
                    "action_took_effect": SystemOneAnswer(type: "noul", noul: 0.5),
                    "screen_blocker": SystemOneAnswer(type: "choice", choice: "captcha_or_bot_check", confidence: 0.96),
                    "next_route": SystemOneAnswer(type: "choice", choice: "ask_user", confidence: 0.95),
                ],
                timing: SparkScoreTiming(engineMs: 148)
            )
        }

        let engine = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .balanced, maxSteps: 3),
            backend: backend,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuator,
            enableTakeoverMonitor: false
        )
        let outcome = await engine.runGoalAndWait("Check flight status")
        XCTAssertEqual(backend.chatCalls.count, 0)
        XCTAssertEqual(actuator.executed.count, 0)
        if case let .needsUserInput(q) = outcome.finalPhase {
            XCTAssertTrue(q.contains("CAPTCHA"))
        } else {
            XCTFail("Expected needsUserInput for CAPTCHA, got \(outcome.finalPhase)")
        }
    }

    func testAnnotateAndClearAnnotationsLifecycle() async {
        let backend = FakeGlitterBackend()
        backend.chatQueue = [
            Q435bChatResponse(toolCalls: [
                ParsedToolCall(id: "a1", name: "annotate", argumentsJSON: #"{"x":240,"y":60,"label":"Dark Mode Toggle","style":"ring"}"#),
                ParsedToolCall(id: "a2", name: "done", argumentsJSON: #"{"text":"Highlighted Dark Mode toggle"}"#),
            ]),
        ]
        let engine = TripleLindyEngine(
            config: TripleLindyConfig(enableSafetyGate: false, enableVisionWatch: false),
            backend: backend,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: FakeActuator(),
            enableTakeoverMonitor: false
        )

        let outcome = await engine.runGoalAndWait("Where is Dark Mode?")
        XCTAssertEqual(outcome.annotations.count, 1)
        XCTAssertEqual(outcome.annotations[0].label, "Dark Mode Toggle")
        engine.clearAnnotations()
        XCTAssertTrue(engine.activeAnnotations.isEmpty)
    }

    func testEarlyStartWhileSpeakingAndTakeoverInterrupt() async throws {
        let backend = FakeGlitterBackend()
        backend.chatQueue = [
            Q435bChatResponse(toolCalls: [ParsedToolCall(id: "o1", name: "open_app", argumentsJSON: #"{"name":"Safari"}"#)]),
            Q435bChatResponse(toolCalls: [ParsedToolCall(id: "d1", name: "done", argumentsJSON: #"{"text":"Opened Safari"}"#)]),
        ]
        backend.systemOneHandler = { _, _, images, priority, _ in
            if priority == "pause" && images.isEmpty {
                return SystemOneResponse(
                    model: "sparkscore-d3",
                    answers: [
                        "intent_ready": SystemOneAnswer(type: "noul", noul: 0.91),
                        "likely_destructive": SystemOneAnswer(type: "noul", noul: 0.03),
                    ],
                    timing: SparkScoreTiming(engineMs: 105)
                )
            }
            return SystemOneResponse(
                model: "sparkscore-d3",
                answers: [
                    "goal_achieved": SystemOneAnswer(type: "noul", noul: 0.1),
                    "action_took_effect": SystemOneAnswer(type: "noul", noul: 0.9),
                    "screen_blocker": SystemOneAnswer(type: "choice", choice: "none", confidence: 0.95),
                    "next_route": SystemOneAnswer(type: "choice", choice: "act_fast", confidence: 0.95),
                    "risk": SystemOneAnswer(type: "score", score: 0.05, probabilities: ["0": 0.95]),
                    "needs_confirm": SystemOneAnswer(type: "noul", noul: 0.02),
                    "matches_goal": SystemOneAnswer(type: "noul", noul: 0.96),
                ],
                timing: SparkScoreTiming(engineMs: 140)
            )
        }

        let actuator = FakeActuator()
        let engine = TripleLindyEngine(
            config: TripleLindyConfig(enableEarlyStart: true),
            backend: backend,
            capturer: FakeCapturer(),
            contextProvider: FakeContextProvider(),
            actuator: actuator,
            enableTakeoverMonitor: false
        )
        _ = try await engine.connectAndWarm()

        engine.handlePartialSpeech("Open Safari and search for DGX Spark")
        try await Task.sleep(nanoseconds: 350_000_000)

        XCTAssertTrue(backend.systemOneCalls.contains(where: { $0.priority == "pause" }))
        XCTAssertEqual(actuator.executed.first, .openApp(name: "Safari"))

        engine.pauseForHumanTakeover(reason: "Mouse moved by user")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(engine.phase, .pausedByUser(reason: "Mouse moved by user"))
        XCTAssertTrue(backend.interrupted)
    }
}
