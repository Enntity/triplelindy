// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import CoreVideo
import Foundation
import TripleLindyCore
import XCTest

final class HubAndBridgeTests: XCTestCase {
    func testLumaGridDetectsVisualChangeAndMatchesIdenticalFrame() {
        let w = 256, h = 144, bpr = w * 4
        let bufA = [UInt8](repeating: 40, count: bpr * h)
        let bufB = [UInt8](repeating: 40, count: bpr * h)
        let bufC = [UInt8](repeating: 180, count: bpr * h)

        let gA = bufA.withUnsafeBytes { LumaGrid.fromBGRA(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: bpr) }
        let gB = bufB.withUnsafeBytes { LumaGrid.fromBGRA(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: bpr) }
        let gC = bufC.withUnsafeBytes { LumaGrid.fromBGRA(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: bpr) }

        XCTAssertEqual(gA.fingerprint, gB.fingerprint)
        XCTAssertEqual(gA.meanAbsDelta(from: gB), 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(gA.meanAbsDelta(from: gC), 0.4)

        // NV12 Plane 0 (direct Y luminance) should match identically and detect changes cleanly
        let yA = [UInt8](repeating: 60, count: w * h)
        let yB = [UInt8](repeating: 200, count: w * h)
        let nyA = yA.withUnsafeBytes { LumaGrid.fromNV12Plane0(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: w) }
        let nyB = yB.withUnsafeBytes { LumaGrid.fromNV12Plane0(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: w) }
        XCTAssertGreaterThan(nyA.meanAbsDelta(from: nyB), 0.5)
    }

    func testMetalFrameEncoderProducesValidDualScaleJPEGs() throws {
        var pbOpt: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 1280, 800, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pbOpt)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOpt)

        CVPixelBufferLockBaseAddress(pb, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(yBase, 0x7A, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * 800)
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uvBase, 0x80, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * 400)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let enc = MetalFrameEncoder()
        let j1024 = try XCTUnwrap(enc.encodeJPEG(pixelBuffer: pb, targetWidth: 1024, targetHeight: 640, quality: 0.72))
        let j640 = try XCTUnwrap(enc.encodeJPEG(pixelBuffer: pb, targetWidth: 640, targetHeight: 416, quality: 0.65))

        // Valid JPEG SOI marker (0xFF 0xD8)
        XCTAssertEqual(j1024.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertEqual(j640.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertGreaterThan(j1024.count, 500)
        XCTAssertGreaterThan(j640.count, 300)
    }

    func testBinaryFrameHeaderEncodingMatchesHubProtocol() {
        let q4 = CapturedFrame(jpegData: Data([1, 2, 3, 4, 5]), width: 1024, height: 640, displayBounds: .zero)
        let watch = CapturedFrame(jpegData: Data([9, 8, 7]), width: 640, height: 416, displayBounds: .zero)
        let bin = HubGlitterClient.encodeBinaryFrame(seq: 42, actionFrame: q4, watchFrame: watch, requestAck: true)

        // Header: 1(magic) + 1(flags) + 2(w) + 2(h) + 8(seq) + 4(q4len) + 5 + 4(wlen) + 3 = 30 bytes
        XCTAssertEqual(bin.count, 30)
        XCTAssertEqual(bin[0], 0x01)
        XCTAssertEqual(bin[1], 0x00)
        XCTAssertEqual(bin[2], 0x04) // 1024 = 0x0400
        XCTAssertEqual(bin[3], 0x00)
        XCTAssertEqual(bin[13], 42)  // seq low byte
        XCTAssertEqual(bin[17], 5)   // q4_len = 5
        XCTAssertEqual(bin[18..<23], Data([1, 2, 3, 4, 5]))
        XCTAssertEqual(bin[26], 3)   // watch_len = 3
        XCTAssertEqual(bin[27..<30], Data([9, 8, 7]))

        // Pipelined zero-wait single-RTT frame sets bit 0 (NO_ACK)
        let pipelined = HubGlitterClient.encodeBinaryFrame(seq: 43, actionFrame: q4, watchFrame: watch, requestAck: false)
        XCTAssertEqual(pipelined[1], 0x01)
    }

    func testTwoTierSafetyGateSkipsBenignNavigationAndGatesCommits() {
        let safari = DesktopContext(frontmostApp: "Safari", windowTitle: "Docs")
        let mail = DesktopContext(frontmostApp: "Mail", windowTitle: "Inbox")

        // Turbo mode skips extra SparkScore gate for benign reversible navigation
        XCTAssertFalse(SafetyPolicy.needsModelSafetyGate(for: .openApp(name: "Safari"), context: safari, speedMode: .turbo))
        XCTAssertFalse(SafetyPolicy.needsModelSafetyGate(for: .hotkey(keys: ["cmd", "l"]), context: safari, speedMode: .turbo))
        XCTAssertFalse(SafetyPolicy.needsModelSafetyGate(for: .typeText(text: "hello", pressEnter: false), context: safari, speedMode: .turbo))

        // Commit actions and sensitive apps ALWAYS incur SparkScore Knowledge Pack gating
        XCTAssertTrue(SafetyPolicy.needsModelSafetyGate(for: .typeText(text: "hello", pressEnter: true), context: safari, speedMode: .turbo))
        XCTAssertTrue(SafetyPolicy.needsModelSafetyGate(for: .click(x: 500, y: 500, button: "left", clicks: 1, label: "Submit"), context: safari, speedMode: .turbo))
        XCTAssertTrue(SafetyPolicy.needsModelSafetyGate(for: .hotkey(keys: ["cmd", "l"]), context: mail, speedMode: .turbo))
        XCTAssertTrue(SafetyPolicy.needsModelSafetyGate(for: .openApp(name: "Safari"), context: safari, speedMode: .careful))
    }

    @MainActor
    func testAgentLoopUsesPipelinedFastHubBackendAndShortCircuitsOnGoalDone() async {
        final class FakeHub: FastHubBackend, @unchecked Sendable {
            var assignedPrimaryBank: Int = 1
            var assignedEscalationBank: Int? = 2
            var activeHubClients: Int = 2
            var maxHubClients: Int = 3
            var pushedFrames: [(seq: UInt64, awaitAck: Bool, hasWatch: Bool)] = []
            var stepCalls: Int = 0
            var warmBanks: [Int] = []

            func checkHealth() async throws -> GlitterCapabilities {
                GlitterCapabilities(llm: true, scorer: true, device: "Mock GB10")
            }

            func warmQ435b(messages: [[String: Any]], tools: [[String: Any]], reasoningEffort: String, kvBank: Int) async throws -> Q435bTiming {
                warmBanks.append(kvBank)
                return Q435bTiming(kvBank: kvBank, promptTokens: 400)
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
                XCTFail("FastHubBackend should execute coalesced steps, not direct chat")
                return Q435bChatResponse()
            }

            func scoreSystemOne(
                state: String,
                knowledge: String?,
                images: [String],
                remember: Bool,
                priority: String?,
                questions: [String: Any]
            ) async throws -> SystemOneResponse {
                SystemOneResponse(
                    model: "sparkscore-d3",
                    answers: ["needs_confirm": SystemOneAnswer(type: "noul", noul: 0.02)],
                    timing: SparkScoreTiming(engineMs: 108)
                )
            }

            func interruptQ435b() async {}
            func transcribeAudio(wavData: Data) async throws -> String { "" }
            func synthesizeSpeech(text: String) async throws -> Data { Data() }

            func pushBinaryFrame(seq: UInt64, actionFrame: CapturedFrame, watchFrame: CapturedFrame?, awaitAck: Bool) async throws {
                pushedFrames.append((seq, awaitAck, watchFrame != nil))
            }

            func executeCoalescedStep(
                stepNumber: Int,
                speedMode: DiveSpeedMode,
                consecutiveNoEffect: Int,
                goalDoneThreshold: Double,
                watchPayload: (state: String, questions: [String: Any])?,
                chatMessagesWithPlaceholder: [[String: Any]],
                tools: [[String: Any]],
                maxTokens: Int,
                onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
            ) async throws -> CoalescedStepResult {
                stepCalls += 1
                if stepCalls == 1 {
                    XCTAssertNil(watchPayload, "Turbo step 1 skips redundant watch for fast TTFA")
                    return CoalescedStepResult(
                        chatResponse: Q435bChatResponse(
                            toolCalls: [ParsedToolCall(id: "t1", name: "open_app", argumentsJSON: #"{"name":"Safari"}"#)],
                            timing: Q435bTiming(tokPerSec: 112.0, kvBank: assignedPrimaryBank)
                        ),
                        assignedKvBank: assignedPrimaryBank,
                        assignedEffort: "off"
                    )
                }
                XCTAssertNotNil(watchPayload, "Step 2 runs coalesced watch on GB10 loopback")
                return CoalescedStepResult(
                    watchResponse: SystemOneResponse(
                        model: "sparkscore-d3",
                        answers: ["goal_achieved": SystemOneAnswer(type: "noul", noul: 0.94)],
                        timing: SparkScoreTiming(engineMs: 145)
                    ),
                    shortCircuitReason: "goal_achieved",
                    assignedKvBank: assignedPrimaryBank,
                    assignedEffort: "off"
                )
            }
        }

        struct StubCap: ScreenCapturer {
            func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
                CapturedFrame(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]), width: maxWidth, height: 640, displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
            }
        }
        struct StubCtx: DesktopContextProvider {
            func inspect(displayBounds: CGRect) async -> DesktopContext {
                DesktopContext(frontmostApp: "Finder", windowTitle: "Desktop", displayBounds: displayBounds)
            }
        }
        final class StubAct: DesktopActuator, @unchecked Sendable {
            var actions: [ComputerAction] = []
            func execute(action: ComputerAction, displayBounds: CGRect, dryRun: Bool) async throws -> String {
                actions.append(action)
                return "ok"
            }
        }

        let hub = FakeHub()
        let act = StubAct()
        let engine = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .turbo, maxSteps: 4, allowSparkScoreAutoComplete: true, enableContinuousCapture: false),
            backend: hub,
            capturer: StubCap(),
            contextProvider: StubCtx(),
            actuator: act,
            enableTakeoverMonitor: false
        )
        let outcome = await engine.runGoalAndWait("Open Safari")
        XCTAssertEqual(hub.warmBanks, [1], "Client 2 should warm its pinned Bank 1, never Bank 0")
        XCTAssertEqual(hub.pushedFrames.count, 2)
        XCTAssertEqual(hub.pushedFrames.map(\.awaitAck), [false, false], "Hub frames should be pipelined without ACK RTT")
        XCTAssertEqual(act.actions.count, 1)
        if case .completed = outcome.finalPhase {} else {
            XCTFail("Expected completed phase via GB10 short-circuit, got \(outcome.finalPhase)")
        }
    }

    func testCompactReflexActionParserCoversAllDesktopPrimitives() {
        let samples = """
        click(919,79)
        rclick(400,300)
        dclick(500,500)
        move(120,240)
        drag(100,100,800,600)
        scroll(500,500,-300)
        type("say \\"hello\\", world",1)
        key("cmd+shift+p")
        open("Safari")
        url("https://example.com")
        annotate(200,150,"Search bar")
        clear()
        overview()
        wait(250)
        ask("Please solve the CAPTCHA")
        done("Opened Safari and loaded docs")
        """
        let calls = SystemPrompts.parseCompactActions(samples)
        XCTAssertEqual(calls.count, 16)
        let actions = calls.compactMap { $0.toComputerAction() }
        XCTAssertEqual(actions.count, 16)

        XCTAssertEqual(actions[0], .click(x: 919, y: 79, button: "left", clicks: 1, label: ""))
        XCTAssertEqual(actions[1], .click(x: 400, y: 300, button: "right", clicks: 1, label: ""))
        XCTAssertEqual(actions[2], .click(x: 500, y: 500, button: "left", clicks: 2, label: ""))
        XCTAssertEqual(actions[3], .move(x: 120, y: 240))
        XCTAssertEqual(actions[4], .drag(fromX: 100, fromY: 100, toX: 800, toY: 600))
        XCTAssertEqual(actions[5], .scroll(x: 500, y: 500, dx: 0, dy: -300))
        XCTAssertEqual(actions[6], .typeText(text: "say \"hello\", world", pressEnter: true))
        XCTAssertEqual(actions[7], .hotkey(keys: ["cmd", "shift", "p"]))
        XCTAssertEqual(actions[8], .openApp(name: "Safari"))
        XCTAssertEqual(actions[9], .openURL(url: "https://example.com"))
        XCTAssertEqual(actions[11], .clearAnnotations)
        XCTAssertEqual(actions[12], .overview)
        XCTAssertEqual(actions[13], .wait(ms: 250))
        XCTAssertEqual(actions[14], .askUser(question: "Please solve the CAPTCHA"))
        XCTAssertEqual(actions[15], .done(summary: "Opened Safari and loaded docs"))
    }

    func testFoveatedCoordinateRoundTripOnUltrawideDisplay() {
        let foveaBounds = CGRect(x: 1200, y: 60, width: 1440, height: 960)
        let pt = CoordinateMapper.normalizedToDisplayPoint(x: 500, y: 500, displayBounds: foveaBounds)
        XCTAssertEqual(pt.x, 1920)
        XCTAssertEqual(pt.y, 540)
        let back = CoordinateMapper.displayPointToNormalized(point: pt, displayBounds: foveaBounds)
        XCTAssertEqual(back.x, 500)
        XCTAssertEqual(back.y, 500)

        let topLeft = CoordinateMapper.normalizedToDisplayPoint(x: 0, y: 0, displayBounds: foveaBounds)
        XCTAssertEqual(topLeft.x, 1200)
        XCTAssertEqual(topLeft.y, 60)

        let sized = CoordinateMapper.alignedCaptureSize(sourceWidth: 1440, sourceHeight: 960, maxWidth: 896)
        XCTAssertEqual(sized.width, 896)
        XCTAssertEqual(sized.height, 608)
        XCTAssertEqual(sized.visualTokens, 532)
    }

    func testConfigDecodesLegacyJSONMissingNewFoveaKeys() throws {
        let legacyJSON = """
        {
          "glitterURL": "ws://127.0.0.1:18792/ws/dive",
          "speedMode": "turbo",
          "maxCaptureWidth": 1024
        }
        """
        let decoded = try JSONDecoder().decode(TripleLindyConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.glitterURL.absoluteString, "ws://127.0.0.1:18792/ws/dive")
        XCTAssertTrue(decoded.enableFoveatedCapture)
        XCTAssertEqual(decoded.foveaCaptureWidth, 896)
        XCTAssertFalse(decoded.useCompactReflexProtocol)
    }

    func testGoalLikelyTargetsDifferentAppHeuristic() {
        XCTAssertTrue(TripleLindyEngine.goalLikelyTargetsDifferentApp(goal: "Open System Settings", frontmostApp: "Safari"))
        XCTAssertFalse(TripleLindyEngine.goalLikelyTargetsDifferentApp(goal: "Open Safari to microcenter.com", frontmostApp: "Safari"))
        XCTAssertFalse(TripleLindyEngine.goalLikelyTargetsDifferentApp(goal: "Open a browser to Micro Center", frontmostApp: "Safari"))
        XCTAssertFalse(TripleLindyEngine.goalLikelyTargetsDifferentApp(goal: "Find me a DGX Spark on Micro Center", frontmostApp: "Safari"))
    }

    func testCompactParserHandlesMarkdownBulletsAndProsePrefixes() {
        let noisy = """
        - `click(450,320)`
        Action: open("Terminal")
        Next step: type("claude",1);
        """
        let actions = SystemPrompts.parseCompactActions(noisy).compactMap { $0.toComputerAction() }
        XCTAssertEqual(actions.count, 3)
        XCTAssertEqual(actions[0], .click(x: 450, y: 320, button: "left", clicks: 1, label: ""))
        XCTAssertEqual(actions[1], .openApp(name: "Terminal"))
        XCTAssertEqual(actions[2], .typeText(text: "claude", pressEnter: true))
    }

    @MainActor
    func testAgentLoopRetriesEmptyResponseAndRejectsPrematureDoneInsteadOfGivingUp() async {
        final class RetryBackend: GlitterBackend, @unchecked Sendable {
            var responses: [Q435bChatResponse] = [
                // Step 1: empty truncated output (must NOT exit as completed!)
                Q435bChatResponse(content: "", finishReason: "length"),
                // Step 2: premature done before taking any action (must NOT give up!)
                Q435bChatResponse(content: #"done("I couldn't find it")"#),
                // Step 3: actual concrete recovery action
                Q435bChatResponse(content: #"open("Terminal")"#),
                // Step 4: genuine completion after taking action
                Q435bChatResponse(content: #"done("Opened Terminal")"#),
            ]
            var calls = 0
            func checkHealth() async throws -> GlitterCapabilities { GlitterCapabilities(llm: true, scorer: false) }
            func warmQ435b(messages: [[String: Any]], tools: [[String: Any]], reasoningEffort: String, kvBank: Int) async throws -> Q435bTiming { Q435bTiming() }
            func chatQ435b(messages: [[String: Any]], tools: [[String: Any]], reasoningEffort: String, kvBank: Int, maxTokens: Int, toolChoice: String, stream: Bool, onEvent: (@Sendable (Q435bStreamEvent) -> Void)?) async throws -> Q435bChatResponse {
                calls += 1
                return responses.isEmpty ? Q435bChatResponse(content: #"done("Fallback")"#) : responses.removeFirst()
            }
            func interruptQ435b() async {}
            func scoreSystemOne(state: String, knowledge: String?, images: [String], remember: Bool, priority: String?, questions: [String: Any]) async throws -> SystemOneResponse {
                SystemOneResponse(model: "sparkscore-d3", answers: [:], timing: SparkScoreTiming())
            }
            func transcribeAudio(wavData: Data) async throws -> String { "" }
            func synthesizeSpeech(text: String) async throws -> Data { Data() }
        }
        struct Cap: ScreenCapturer {
            func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
                CapturedFrame(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]), width: maxWidth, height: 640, displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
            }
        }
        struct Ctx: DesktopContextProvider {
            func inspect(displayBounds: CGRect) async -> DesktopContext {
                DesktopContext(frontmostApp: "Safari", displayBounds: displayBounds)
            }
        }
        final class Act: DesktopActuator, @unchecked Sendable {
            var ran: [ComputerAction] = []
            func execute(action: ComputerAction, displayBounds: CGRect, dryRun: Bool) async throws -> String {
                ran.append(action)
                return "Opened Terminal"
            }
        }

        let backend = RetryBackend()
        let act = Act()
        let engine = TripleLindyEngine(
            config: TripleLindyConfig(speedMode: .turbo, maxSteps: 8, enableSafetyGate: false, enableVisionWatch: false, enableContinuousCapture: false),
            backend: backend,
            capturer: Cap(),
            contextProvider: Ctx(),
            actuator: act,
            enableTakeoverMonitor: false
        )
        let outcome = await engine.runGoalAndWait("Open Claude code")
        XCTAssertEqual(backend.calls, 4, "Should retry empty response + reject premature done + execute Terminal + finish")
        XCTAssertEqual(act.ran, [.openApp(name: "Terminal")])
        XCTAssertEqual(outcome.finalPhase, .completed(summary: "Opened Terminal"))
    }

    func testParsedToolCallAcceptsDefensiveAliases() {
        XCTAssertEqual(
            ParsedToolCall(id: "1", name: "type", argumentsJSON: #"{"text":"DGX Spark","enter":true}"#).toComputerAction(),
            .typeText(text: "DGX Spark", pressEnter: true)
        )
        XCTAssertEqual(
            ParsedToolCall(id: "2", name: "key", argumentsJSON: #"{"key":"cmd+l"}"#).toComputerAction(),
            .hotkey(keys: ["cmd", "l"])
        )
        XCTAssertEqual(
            ParsedToolCall(id: "3", name: "open", argumentsJSON: #"{"name":"Terminal"}"#).toComputerAction(),
            .openApp(name: "Terminal")
        )
        XCTAssertEqual(
            ParsedToolCall(id: "4", name: "url", argumentsJSON: #"{"url":"https://www.microcenter.com"}"#).toComputerAction(),
            .openURL(url: "https://www.microcenter.com")
        )
        XCTAssertEqual(
            ParsedToolCall(id: "5", name: "rclick", argumentsJSON: #"{"x":200,"y":300}"#).toComputerAction(),
            .click(x: 200, y: 300, button: "right", clicks: 1, label: "")
        )
    }
}
