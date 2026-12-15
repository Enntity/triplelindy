// SPDX-License-Identifier: Apache-2.0
import Foundation
import TripleLindyCore
import XCTest

private final class MockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func setHandler(_ h: ((URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.withLock { handler = h }
    }

    override func startLoading() {
        let h = Self.lock.withLock { Self.handler }
        guard let h else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try h(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class GlitterClientTests: XCTestCase {
    private func makeTestSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func readBody(_ req: URLRequest) -> Data {
        if let body = req.httpBody { return body }
        guard let stream = req.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    func testHealthWarmSseToolCallsAndSystemOne() async throws {
        var sawWarmHeaders = false
        var sawKnowledgeField = false

        MockURLProtocol.setHandler { req in
            let url = req.url!
            let path = url.path
            let makeResp: (Int, String) -> HTTPURLResponse = { code, ct in
                HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": ct])!
            }

            switch path {
            case "/health":
                let json = """
                {
                  "ok": true,
                  "device": "NVIDIA GB10",
                  "capabilities": {"llm": true, "scorer": true, "stt": false, "tts": false},
                  "weight_arena_gib": 39.34,
                  "mem_avail_gib": 61.2,
                  "loaded_sparkles": [
                    {"arch": "sparkscore", "name": "sparkscore-d3"},
                    {"arch": "sparkqwen", "name": "qwen4-35b-a3b"}
                  ]
                }
                """
                return (makeResp(200, "application/json"), Data(json.utf8))

            case "/v1/chat/warm":
                sawWarmHeaders = (req.value(forHTTPHeaderField: "x-sparklive-bank") == "0")
                let json = """
                {"ok":true,"usage":{"prompt_tokens":512,"completion_tokens":0,"prompt_tokens_details":{"cached_tokens":512}},"timing":{"prefill_ms":0.03,"kv_bank":0}}
                """
                return (makeResp(200, "application/json"), Data(json.utf8))

            case "/v1/chat/completions":
                let sse = [
                    #"data: {"choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"click","arguments":""}}]}}]}"#,
                    #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"x\":420,"}}]}}]}"#,
                    #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"y\":280,\"label\":\"Compose\"}"}}]}}]}"#,
                    #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":1000,"completion_tokens":18,"prompt_tokens_details":{"cached_tokens":600}},"timing":{"prefill_ms":65.0,"decode_ms":140.0,"vision_ms":42.0,"tok_per_sec":128.5,"kv_bank":0,"dflash2_steps":5,"dflash2_avg_accept":3.6}}"#,
                    "data: [DONE]",
                ].joined(separator: "\n\n") + "\n\n"
                return (makeResp(200, "text/event-stream"), Data(sse.utf8))

            case "/v1/systemone":
                let body = self.readBody(req)
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   obj["knowledge"] as? String != nil {
                    sawKnowledgeField = true
                }
                let json = """
                {
                  "model": "sparkscore-d3",
                  "answers": {
                    "needs_confirm": {"type": "noul", "noul": 0.08},
                    "risk": {"type": "score", "score": 0.12, "confidence": 0.89, "probabilities": {"0": 0.89, "1": 0.11}}
                  },
                  "timing": {"render_ms": 1.1, "engine_ms": 111.4, "answer_ms": 0.2, "total_ms": 112.7},
                  "pack": "held",
                  "pack_tokens": 240,
                  "prefix_tokens": 310
                }
                """
                return (makeResp(200, "application/json"), Data(json.utf8))

            default:
                return (makeResp(404, "application/json"), Data("{}".utf8))
            }
        }

        let cfg = TripleLindyConfig(glitterURL: URL(string: "http://127.0.0.1:8791")!)
        let client = GlitterClient(config: cfg, session: makeTestSession())

        let caps = try await client.checkHealth()
        XCTAssertTrue(caps.llm)
        XCTAssertTrue(caps.scorer)
        XCTAssertEqual(caps.device, "NVIDIA GB10")

        let warm = try await client.warmQ435b(
            messages: SystemPrompts.warmMessages(),
            tools: SystemPrompts.q435bTools,
            reasoningEffort: "off",
            kvBank: 0
        )
        XCTAssertTrue(sawWarmHeaders)
        XCTAssertEqual(warm.cachedTokens, 512)

        final class FlagBox: @unchecked Sendable { var startedTool: String = "" }
        let box = FlagBox()
        let chat = try await client.chatQ435b(
            messages: SystemPrompts.warmMessages(),
            tools: SystemPrompts.q435bTools,
            reasoningEffort: "off",
            kvBank: 0,
            maxTokens: 128,
            toolChoice: "auto",
            stream: true,
            onEvent: { ev in
                if case let .toolNameStarted(_, name) = ev { box.startedTool = name }
            }
        )
        XCTAssertEqual(box.startedTool, "click")
        XCTAssertEqual(chat.toolCalls.count, 1)
        XCTAssertEqual(
            chat.toolCalls[0].toComputerAction(),
            .click(x: 420, y: 280, button: "left", clicks: 1, label: "Compose")
        )
        XCTAssertEqual(chat.timing.tokPerSec, 128.5, accuracy: 0.01)
        XCTAssertEqual(chat.timing.cacheHitPercent, 60.0, accuracy: 0.01)
        XCTAssertEqual(chat.timing.dflash2AvgAccept, 3.6, accuracy: 0.01)

        let s1 = try await client.scoreSystemOne(
            state: "Click search bar",
            knowledge: SafetyPolicy.defaultKnowledgePack,
            images: [],
            remember: false,
            priority: "pause",
            questions: ["needs_confirm": ["type": "noul", "instructions": "Confirm?"]]
        )
        XCTAssertTrue(sawKnowledgeField)
        XCTAssertEqual(s1.noul("needs_confirm"), 0.08, accuracy: 0.001)
        XCTAssertEqual(s1.timing.packStatus, "held")
        XCTAssertEqual(s1.timing.engineMs, 111.4, accuracy: 0.01)
    }

    func testOpportunisticGpuBusyReturnsTypedError() async {
        MockURLProtocol.setHandler { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data(#"{"ok":false,"error":"gpu_busy_opportunistic"}"#.utf8))
        }

        let client = GlitterClient(
            config: TripleLindyConfig(glitterURL: URL(string: "http://127.0.0.1:8791")!),
            session: makeTestSession()
        )
        do {
            _ = try await client.scoreSystemOne(
                state: "test",
                knowledge: nil,
                images: [],
                remember: false,
                priority: "opportunistic",
                questions: ["q": ["type": "noul"]]
            )
            XCTFail("Expected gpuBusy error")
        } catch let err as GlitterError {
            if case .gpuBusy = err {
                // expected
            } else {
                XCTFail("Unexpected GlitterError: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
