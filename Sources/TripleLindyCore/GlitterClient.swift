// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Errors raised when talking to Glitter (`sparkscore` + `q435b`).
public enum GlitterError: Error, LocalizedError, Equatable, Sendable {
    case invalidResponse(String)
    case httpError(statusCode: Int, message: String)
    case gpuBusy(String)
    case sparkleUnavailable(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .invalidResponse(msg): return "Invalid Glitter response: \(msg)"
        case let .httpError(code, msg): return "Glitter HTTP \(code): \(msg)"
        case let .gpuBusy(reason): return "Glitter GPU busy (\(reason))"
        case let .sparkleUnavailable(name): return "Required Glitter Sparkle not loaded: \(name)"
        case .cancelled: return "Request cancelled"
        }
    }
}

/// One parsed tool call returned by Q435B (`/v1/chat/completions`).
public struct ParsedToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    public var argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public func decodeArguments() -> [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    public func toComputerAction() -> ComputerAction? {
        let args = decodeArguments()
        switch name.lowercased() {
        case "click", "left_click":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            let button = (args["button"] as? String)?.lowercased() == "right" ? "right" : "left"
            let clicks = max(1, min(3, intArg(args["clicks"]) ?? 1))
            let label = (args["label"] as? String) ?? ""
            return .click(x: clampGrid(x), y: clampGrid(y), button: button, clicks: clicks, label: label)

        case "rclick", "right_click":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            let label = (args["label"] as? String) ?? ""
            return .click(x: clampGrid(x), y: clampGrid(y), button: "right", clicks: 1, label: label)

        case "dclick", "double_click":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            let label = (args["label"] as? String) ?? ""
            return .click(x: clampGrid(x), y: clampGrid(y), button: "left", clicks: 2, label: label)

        case "move", "move_mouse":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            return .move(x: clampGrid(x), y: clampGrid(y))

        case "drag":
            guard let fx = intArg(args["from_x"]), let fy = intArg(args["from_y"]),
                  let tx = intArg(args["to_x"]), let ty = intArg(args["to_y"]) else { return nil }
            return .drag(fromX: clampGrid(fx), fromY: clampGrid(fy), toX: clampGrid(tx), toY: clampGrid(ty))

        case "type_text", "type", "input_text":
            guard let text = stringArg(args["text"])
                ?? stringArg(args["value"])
                ?? stringArg(args["content"])
                ?? stringArg(args["query"]) else { return nil }
            let enter = boolArg(args["press_enter"]) ?? boolArg(args["enter"]) ?? boolArg(args["submit"]) ?? false
            return .typeText(text: text, pressEnter: enter)

        case "hotkey", "key", "press_key", "shortcut":
            if let arr = args["keys"] as? [Any] {
                let keys = arr.compactMap { stringArg($0) }.filter { !$0.isEmpty }
                if !keys.isEmpty { return .hotkey(keys: keys) }
            }
            if let s = stringArg(args["keys"]) ?? stringArg(args["key"]) ?? stringArg(args["shortcut"]) {
                let keys = s.split(whereSeparator: { $0 == "+" || $0 == "," || $0 == " " }).map(String.init).filter { !$0.isEmpty }
                if !keys.isEmpty { return .hotkey(keys: keys) }
            }
            return nil

        case "scroll":
            let x = clampGrid(intArg(args["x"]) ?? 500)
            let y = clampGrid(intArg(args["y"]) ?? 500)
            let dx = intArg(args["dx"]) ?? 0
            var dy = intArg(args["dy"]) ?? -4
            if args["dy"] == nil, let dir = stringArg(args["direction"])?.lowercased() {
                dy = dir == "up" ? 5 : -5
            }
            return .scroll(x: x, y: y, dx: dx, dy: dy)

        case "open_app", "open", "launch_app":
            guard let app = stringArg(args["name"]) ?? stringArg(args["app"]), !app.isEmpty else { return nil }
            return .openApp(name: app)

        case "open_url", "url", "navigate":
            guard let url = stringArg(args["url"]) ?? stringArg(args["href"]), !url.isEmpty else { return nil }
            return .openURL(url: url)

        case "run_in_terminal", "terminal", "term":
            guard let cmd = stringArg(args["command"]) ?? stringArg(args["cmd"]),
                  !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .runInTerminal(command: cmd)

        case "annotate":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            let w = max(16, min(1000, intArg(args["width"]) ?? 70))
            let h = max(16, min(1000, intArg(args["height"]) ?? 40))
            let label = stringArg(args["label"]) ?? ""
            let styleRaw = (stringArg(args["style"]) ?? "ring").lowercased()
            let style = AnnotationStyle(rawValue: styleRaw) ?? .ring
            return .annotate(x: clampGrid(x), y: clampGrid(y), width: w, height: h, label: label, style: style)

        case "clear_annotations", "clear":
            return .clearAnnotations

        case "zoom", "zoom_screenshot":
            guard let x = intArg(args["x"]), let y = intArg(args["y"]) else { return nil }
            let w = max(120, min(900, intArg(args["width"]) ?? intArg(args["w"]) ?? 360))
            let h = max(120, min(900, intArg(args["height"]) ?? intArg(args["h"]) ?? 280))
            return .zoom(x: clampGrid(x), y: clampGrid(y), width: w, height: h)

        case "overview", "full_screen", "zoom_out":
            return .overview

        case "wait":
            let ms = max(100, min(5000, intArg(args["ms"]) ?? 500))
            return .wait(ms: ms)

        case "speak":
            guard let text = stringArg(args["text"]), !text.isEmpty else { return nil }
            return .speak(text: text)

        case "ask_user", "ask":
            let q = stringArg(args["text"]) ?? stringArg(args["question"]) ?? "Need your input to continue."
            return .askUser(question: q)

        case "done", "finish", "complete":
            let summary = stringArg(args["text"]) ?? stringArg(args["summary"]) ?? "Done."
            return .done(summary: summary)

        default:
            return nil
        }
    }

    private func clampGrid(_ v: Int) -> Int {
        min(max(v, 0), 1000)
    }

    private func intArg(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d.rounded()) }
        if let n = v as? NSNumber { return Int(n.doubleValue.rounded()) }
        if let s = v as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return Int(d.rounded()) }
        return nil
    }

    private func boolArg(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String {
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private func stringArg(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
}

/// Complete response from Q435B (`/v1/chat/completions`).
public struct Q435bChatResponse: Equatable, Sendable {
    public var content: String
    public var reasoningContent: String
    public var toolCalls: [ParsedToolCall]
    public var finishReason: String
    public var timing: Q435bTiming

    public init(
        content: String = "",
        reasoningContent: String = "",
        toolCalls: [ParsedToolCall] = [],
        finishReason: String = "stop",
        timing: Q435bTiming = Q435bTiming()
    ) {
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.timing = timing
    }
}

/// Live streaming event emitted while Q435B generates tokens over SSE.
public enum Q435bStreamEvent: Sendable {
    case contentDelta(String)
    case reasoningDelta(String)
    case toolNameStarted(index: Int, name: String)
}

/// Abstraction over Glitter HTTP API so `AgentLoop` can be thoroughly tested with mocks.
public protocol GlitterBackend: Sendable {
    func checkHealth() async throws -> GlitterCapabilities
    func warmQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int
    ) async throws -> Q435bTiming
    func chatQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int,
        maxTokens: Int,
        toolChoice: String,
        stream: Bool,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> Q435bChatResponse
    func interruptQ435b() async
    func scoreSystemOne(
        state: String,
        knowledge: String?,
        images: [String],
        remember: Bool,
        priority: String?,
        questions: [String: Any]
    ) async throws -> SystemOneResponse
    func transcribeAudio(wavData: Data) async throws -> String
    func synthesizeSpeech(text: String) async throws -> Data
}

/// Native `URLSession` client speaking Glitter's exact wire protocol for `sparkscore` and `q435b`.
public final class GlitterClient: GlitterBackend, @unchecked Sendable {
    public let config: TripleLindyConfig
    private let session: URLSession

    public init(config: TripleLindyConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let sc = URLSessionConfiguration.default
            sc.timeoutIntervalForRequest = 60
            sc.timeoutIntervalForResource = 120
            sc.waitsForConnectivity = false
            self.session = URLSession(configuration: sc)
        }
    }

    public func checkHealth() async throws -> GlitterCapabilities {
        var caps = GlitterCapabilities()

        let llmHealth = try await fetchHealth(baseURL: config.effectiveQ435bURL)
        caps = llmHealth

        if !config.isUnifiedGlitter {
            let scHealth = try await fetchHealth(baseURL: config.effectiveSparkscoreURL)
            caps.scorer = caps.scorer || scHealth.scorer
            for sp in scHealth.loadedSparkles where !caps.loadedSparkles.contains(sp) {
                caps.loadedSparkles.append(sp)
            }
        }
        return caps
    }

    private func fetchHealth(baseURL: URL) async throws -> GlitterCapabilities {
        let url = endpoint(baseURL, path: "/health")
        var req = makeRequest(url: url, method: "GET")
        req.timeoutInterval = 8
        let (data, resp) = try await session.data(for: req)
        try ensureOK(resp: resp, data: data)

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GlitterError.invalidResponse("Non-JSON /health payload")
        }

        var caps = GlitterCapabilities()
        if let c = obj["capabilities"] as? [String: Any] {
            caps.llm = (c["llm"] as? Bool) ?? false
            caps.scorer = (c["scorer"] as? Bool) ?? false
            caps.stt = (c["stt"] as? Bool) ?? false
            caps.tts = (c["tts"] as? Bool) ?? false
        } else if (obj["status"] as? String) == "ok" {
            // Standalone `glitter serve-sparkscore` returns `{"status":"ok"}`.
            caps.scorer = true
        }
        caps.device = (obj["device"] as? String) ?? ""
        caps.weightArenaGiB = obj["weight_arena_gib"] as? Double
        caps.memAvailGiB = obj["mem_avail_gib"] as? Double
        if let loaded = obj["loaded_sparkles"] as? [[String: Any]] {
            caps.loadedSparkles = loaded.compactMap { item in
                let arch = item["arch"] as? String ?? ""
                let name = item["name"] as? String ?? ""
                return name.isEmpty ? arch : "\(arch):\(name)"
            }
        } else if let loadedStrs = obj["loaded_sparkles"] as? [String] {
            caps.loadedSparkles = loadedStrs
        }

        // Fallback probe of `/v1/models` if capabilities were omitted (e.g. standalone servers).
        if !caps.llm && !caps.scorer {
            let mURL = endpoint(baseURL, path: "/v1/models")
            let mReq = makeRequest(url: mURL, method: "GET")
            if let (mData, mResp) = try? await session.data(for: mReq),
               let http = mResp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let mObj = try? JSONSerialization.jsonObject(with: mData) as? [String: Any] {
                let ids: [String] = {
                    if let arr = mObj["data"] as? [[String: Any]] {
                        return arr.compactMap { $0["id"] as? String }
                    }
                    if let arr = mObj["models"] as? [[String: Any]] {
                        return arr.compactMap { $0["name"] as? String }
                    }
                    return []
                }()
                if ids.contains(where: { $0.contains("qwen4") || $0.contains("sparkqwen") }) {
                    caps.llm = true
                }
                if ids.contains(where: { $0.contains("sparkscore") || $0.contains("jev") }) {
                    caps.scorer = true
                }
            }
        }

        return caps
    }

    public func warmQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int
    ) async throws -> Q435bTiming {
        let t0 = Date()
        let url = endpoint(config.effectiveQ435bURL, path: "/v1/chat/warm")
        var body: [String: Any] = [
            "model": config.q435bModel,
            "messages": messages,
            "reasoning_effort": reasoningEffort,
            "skip_thinking": reasoningEffort == "off",
            "kv_bank": kvBank,
            "priority": kvBank == 0 ? "foreground" : "background",
        ]
        if !tools.isEmpty {
            body["tools"] = tools
        }
        var req = try makeJSONRequest(url: url, body: body)
        req.setValue(kvBank == 0 ? "foreground" : "background", forHTTPHeaderField: "x-lloom-request-class")
        req.setValue(String(kvBank), forHTTPHeaderField: "x-sparklive-bank")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
            return Q435bTiming(kvBank: kvBank, wallMs: Date().timeIntervalSince(t0) * 1000.0)
        }
        try ensureOK(resp: resp, data: data)

        let wallMs = Date().timeIntervalSince(t0) * 1000.0
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Q435bTiming(kvBank: kvBank, wallMs: wallMs)
        }
        return parseQ435bTiming(root: obj, wallMs: wallMs, defaultBank: kvBank)
    }

    public func chatQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int,
        maxTokens: Int,
        toolChoice: String,
        stream: Bool,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> Q435bChatResponse {
        let t0 = Date()
        let url = endpoint(config.effectiveQ435bURL, path: "/v1/chat/completions")
        var body: [String: Any] = [
            "model": config.q435bModel,
            "messages": messages,
            "reasoning_effort": reasoningEffort,
            "skip_thinking": reasoningEffort == "off",
            "kv_bank": kvBank,
            "max_tokens": maxTokens,
            "temperature": 0.1,
            "stream": stream,
            "priority": "foreground",
        ]
        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = toolChoice
        }
        var req = try makeJSONRequest(url: url, body: body)
        req.setValue("foreground", forHTTPHeaderField: "x-lloom-request-class")
        req.setValue(String(kvBank), forHTTPHeaderField: "x-sparklive-bank")

        if !stream {
            let (data, resp) = try await session.data(for: req)
            try ensureOK(resp: resp, data: data)
            let wallMs = Date().timeIntervalSince(t0) * 1000.0
            return try parseNonStreamingChat(data: data, wallMs: wallMs, defaultBank: kvBank)
        }

        // Real-time SSE streaming: cancelling this Task tears down the TCP stream, which
        // immediately triggers Glitter's `is_client_disconnected(fd)` check (<= 1 token cancel).
        let (bytes, resp) = try await session.bytes(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            let msg = String(data: errData, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            if http.statusCode == 503 {
                throw GlitterError.gpuBusy(msg)
            }
            throw GlitterError.httpError(statusCode: http.statusCode, message: msg)
        }

        var content = ""
        var reasoning = ""
        var finishReason = "stop"
        var timing = Q435bTiming(kvBank: kvBank)
        var toolAccum: [Int: (id: String, name: String, args: String)] = [:]
        var announcedTools: Set<Int> = []

        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }

                if obj["usage"] != nil || obj["timing"] != nil {
                    let parsed = parseQ435bTiming(
                        root: obj,
                        wallMs: Date().timeIntervalSince(t0) * 1000.0,
                        defaultBank: kvBank
                    )
                    timing = mergeTiming(base: timing, incoming: parsed)
                }

                if let choices = obj["choices"] as? [[String: Any]], let first = choices.first {
                    if let fr = first["finish_reason"] as? String, !fr.isEmpty {
                        finishReason = fr
                    }
                    if let delta = first["delta"] as? [String: Any] {
                        if let c = delta["content"] as? String, !c.isEmpty {
                            content += c
                            onEvent?(.contentDelta(c))
                        }
                        if let rc = delta["reasoning_content"] as? String, !rc.isEmpty {
                            reasoning += rc
                            onEvent?(.reasoningDelta(rc))
                        }
                        if let tcs = delta["tool_calls"] as? [[String: Any]] {
                            for tc in tcs {
                                let idx = (tc["index"] as? Int) ?? 0
                                var slot = toolAccum[idx] ?? (id: "call_\(idx)", name: "", args: "")
                                if let id = tc["id"] as? String, !id.isEmpty {
                                    slot.id = id
                                }
                                if let fn = tc["function"] as? [String: Any] {
                                    if let nm = fn["name"] as? String, !nm.isEmpty {
                                        slot.name += nm
                                        if !announcedTools.contains(idx) {
                                            announcedTools.insert(idx)
                                            onEvent?(.toolNameStarted(index: idx, name: slot.name))
                                        }
                                    }
                                    if let argFrag = fn["arguments"] as? String, !argFrag.isEmpty {
                                        slot.args += argFrag
                                    }
                                }
                                toolAccum[idx] = slot
                            }
                        }
                    }
                }
            }
        } catch is CancellationError {
            throw GlitterError.cancelled
        }

        timing.wallMs = Date().timeIntervalSince(t0) * 1000.0
        let sortedCalls = toolAccum.keys.sorted().compactMap { k -> ParsedToolCall? in
            guard let item = toolAccum[k], !item.name.isEmpty else { return nil }
            let args = item.args.isEmpty ? "{}" : item.args
            return ParsedToolCall(id: item.id, name: item.name, argumentsJSON: args)
        }

        return Q435bChatResponse(
            content: content,
            reasoningContent: reasoning,
            toolCalls: sortedCalls,
            finishReason: finishReason,
            timing: timing
        )
    }

    public func interruptQ435b() async {
        let url = endpoint(config.effectiveQ435bURL, path: "/v1/chat/interrupt")
        var req = makeRequest(url: url, method: "POST")
        req.timeoutInterval = 3
        _ = try? await session.data(for: req)
    }

    public func scoreSystemOne(
        state: String,
        knowledge: String?,
        images: [String],
        remember: Bool,
        priority: String?,
        questions: [String: Any]
    ) async throws -> SystemOneResponse {
        let t0 = Date()
        let url = endpoint(config.effectiveSparkscoreURL, path: "/v1/systemone")
        var body: [String: Any] = [
            "model": config.sparkscoreModel,
            "state": state,
            "remember": remember,
            "questions": questions,
        ]
        if let knowledge, !knowledge.isEmpty {
            body["knowledge"] = knowledge
        }
        if !images.isEmpty {
            body["images"] = images
        }
        if let priority, !priority.isEmpty {
            body["priority"] = priority
        }

        let req = try makeJSONRequest(url: url, body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 503 {
            let msg = String(data: data, encoding: .utf8) ?? "busy"
            throw GlitterError.gpuBusy(msg)
        }
        try ensureOK(resp: resp, data: data)

        let wallMs = Date().timeIntervalSince(t0) * 1000.0
        return try parseSystemOneResponse(data: data, wallMs: wallMs)
    }

    public func transcribeAudio(wavData: Data) async throws -> String {
        let url = endpoint(config.glitterURL, path: "/v1/audio/transcriptions")
        let boundary = "TripleLindyBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var req = makeRequest(url: url, method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await session.data(for: req)
        try ensureOK(resp: resp, data: data)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["text"] as? String else {
            throw GlitterError.invalidResponse("Missing 'text' in transcription response")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func synthesizeSpeech(text: String) async throws -> Data {
        let url = endpoint(config.glitterURL, path: "/v1/audio/speech")
        let req = try makeJSONRequest(url: url, body: [
            "input": text,
            "response_format": "wav",
        ])
        let (data, resp) = try await session.data(for: req)
        try ensureOK(resp: resp, data: data)
        return data
    }

    // MARK: - Helpers & Parsers

    private func endpoint(_ base: URL, path: String) -> URL {
        let cleanBase = base.absoluteString.hasSuffix("/")
            ? String(base.absoluteString.dropLast())
            : base.absoluteString
        return URL(string: cleanBase + path) ?? base.appendingPathComponent(path)
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let key = config.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func makeJSONRequest(url: URL, body: [String: Any]) throws -> URLRequest {
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        return req
    }

    private func ensureOK(resp: URLResponse, data: Data) throws {
        guard let http = resp as? HTTPURLResponse else {
            throw GlitterError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            if http.statusCode == 503 {
                throw GlitterError.gpuBusy(text)
            }
            throw GlitterError.httpError(statusCode: http.statusCode, message: text)
        }
    }

    private func parseNonStreamingChat(data: Data, wallMs: Double, defaultBank: Int) throws -> Q435bChatResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GlitterError.invalidResponse("Malformed JSON from /v1/chat/completions")
        }
        let timing = parseQ435bTiming(root: obj, wallMs: wallMs, defaultBank: defaultBank)
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else {
            throw GlitterError.invalidResponse("Missing choices in chat response")
        }
        let finishReason = (first["finish_reason"] as? String) ?? "stop"
        let msg = first["message"] as? [String: Any] ?? [:]
        let content = (msg["content"] as? String) ?? ""
        let reasoning = (msg["reasoning_content"] as? String) ?? ""
        var calls: [ParsedToolCall] = []
        if let rawCalls = msg["tool_calls"] as? [[String: Any]] {
            for (idx, tc) in rawCalls.enumerated() {
                let id = (tc["id"] as? String) ?? "call_\(idx)"
                let fn = (tc["function"] as? [String: Any]) ?? tc
                guard let name = fn["name"] as? String, !name.isEmpty else { continue }
                let args: String
                if let s = fn["arguments"] as? String {
                    args = s
                } else if let argObj = fn["arguments"],
                          let argData = try? JSONSerialization.data(withJSONObject: argObj),
                          let argStr = String(data: argData, encoding: .utf8) {
                    args = argStr
                } else {
                    args = "{}"
                }
                calls.append(ParsedToolCall(id: id, name: name, argumentsJSON: args))
            }
        }
        return Q435bChatResponse(
            content: content,
            reasoningContent: reasoning,
            toolCalls: calls,
            finishReason: finishReason,
            timing: timing
        )
    }

    private func parseQ435bTiming(root: [String: Any], wallMs: Double, defaultBank: Int) -> Q435bTiming {
        var t = Q435bTiming(kvBank: defaultBank, wallMs: wallMs)
        if let usage = root["usage"] as? [String: Any] {
            t.promptTokens = (usage["prompt_tokens"] as? Int) ?? 0
            t.completionTokens = (usage["completion_tokens"] as? Int) ?? 0
            if let details = usage["prompt_tokens_details"] as? [String: Any] {
                t.cachedTokens = (details["cached_tokens"] as? Int) ?? 0
            }
        }
        if let tm = root["timing"] as? [String: Any] {
            t.prefillMs = (tm["prefill_ms"] as? Double) ?? 0
            t.decodeMs = (tm["decode_ms"] as? Double) ?? 0
            t.visionMs = (tm["vision_ms"] as? Double) ?? 0
            t.tokPerSec = (tm["tok_per_sec"] as? Double) ?? 0
            t.kvBank = (tm["kv_bank"] as? Int) ?? defaultBank
            t.dflash2Steps = (tm["dflash2_steps"] as? Int) ?? 0
            t.dflash2AvgAccept = (tm["dflash2_avg_accept"] as? Double) ?? 0
        }
        return t
    }

    private func mergeTiming(base: Q435bTiming, incoming: Q435bTiming) -> Q435bTiming {
        var out = base
        if incoming.prefillMs > 0 { out.prefillMs = incoming.prefillMs }
        if incoming.decodeMs > 0 { out.decodeMs = incoming.decodeMs }
        if incoming.visionMs > 0 { out.visionMs = incoming.visionMs }
        if incoming.tokPerSec > 0 { out.tokPerSec = incoming.tokPerSec }
        out.kvBank = incoming.kvBank
        if incoming.promptTokens > 0 { out.promptTokens = incoming.promptTokens }
        if incoming.completionTokens > 0 { out.completionTokens = incoming.completionTokens }
        if incoming.cachedTokens > 0 { out.cachedTokens = incoming.cachedTokens }
        if incoming.dflash2Steps > 0 { out.dflash2Steps = incoming.dflash2Steps }
        if incoming.dflash2AvgAccept > 0 { out.dflash2AvgAccept = incoming.dflash2AvgAccept }
        out.wallMs = incoming.wallMs
        return out
    }

    private func parseSystemOneResponse(data: Data, wallMs: Double) throws -> SystemOneResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GlitterError.invalidResponse("Malformed JSON from /v1/systemone")
        }
        let model = (obj["model"] as? String) ?? config.sparkscoreModel
        let rawAnswers = (obj["answers"] as? [String: Any]) ?? [:]
        var answers: [String: SystemOneAnswer] = [:]
        for (key, value) in rawAnswers {
            guard let a = value as? [String: Any] else { continue }
            let type = (a["type"] as? String) ?? ""
            var probs: [String: Double] = [:]
            if let pObj = a["probabilities"] as? [String: Any] {
                for (pk, pv) in pObj {
                    if let d = pv as? Double { probs[pk] = d }
                    else if let n = pv as? NSNumber { probs[pk] = n.doubleValue }
                }
            }
            answers[key] = SystemOneAnswer(
                type: type,
                noul: (a["noul"] as? Double) ?? (a["noul"] as? NSNumber)?.doubleValue,
                choice: a["choice"] as? String,
                score: (a["score"] as? Double) ?? (a["score"] as? NSNumber)?.doubleValue,
                confidence: (a["confidence"] as? Double) ?? (a["confidence"] as? NSNumber)?.doubleValue,
                probabilities: probs
            )
        }

        let tm = obj["timing"] as? [String: Any] ?? [:]
        let timing = SparkScoreTiming(
            renderMs: (tm["render_ms"] as? Double) ?? 0,
            engineMs: (tm["engine_ms"] as? Double) ?? 0,
            answerMs: (tm["answer_ms"] as? Double) ?? 0,
            totalMs: (tm["total_ms"] as? Double) ?? 0,
            wallMs: wallMs,
            packStatus: (obj["pack"] as? String) ?? "",
            packTokens: (obj["pack_tokens"] as? Int) ?? 0,
            prefixTokens: (obj["prefix_tokens"] as? Int) ?? 0
        )
        return SystemOneResponse(model: model, answers: answers, timing: timing)
    }
}
