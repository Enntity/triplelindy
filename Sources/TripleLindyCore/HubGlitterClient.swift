// SPDX-License-Identifier: Apache-2.0
import Foundation
import os

/// Result of a single-RTT coalesced step executed through `triplelindy-hub` on the GB10.
public struct CoalescedStepResult: Sendable {
    public var watchResponse: SystemOneResponse?
    public var shortCircuitReason: String?
    public var chatResponse: Q435bChatResponse?
    public var assignedKvBank: Int
    public var assignedEffort: String
    public var queueMs: Double
    public var hubTotalMs: Double

    public init(
        watchResponse: SystemOneResponse? = nil,
        shortCircuitReason: String? = nil,
        chatResponse: Q435bChatResponse? = nil,
        assignedKvBank: Int = 0,
        assignedEffort: String = "off",
        queueMs: Double = 0,
        hubTotalMs: Double = 0
    ) {
        self.watchResponse = watchResponse
        self.shortCircuitReason = shortCircuitReason
        self.chatResponse = chatResponse
        self.assignedKvBank = assignedKvBank
        self.assignedEffort = assignedEffort
        self.queueMs = queueMs
        self.hubTotalMs = hubTotalMs
    }
}

/// Optional high-speed binary transport extension supported by `HubGlitterClient` (`ws://host:8792/ws/dive`).
public protocol FastHubBackend: GlitterBackend {
    var assignedPrimaryBank: Int { get }
    var assignedEscalationBank: Int? { get }
    var activeHubClients: Int { get }
    var maxHubClients: Int { get }
    func disconnect()

    func pushBinaryFrame(
        seq: UInt64,
        actionFrame: CapturedFrame,
        watchFrame: CapturedFrame?,
        awaitAck: Bool
    ) async throws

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
    ) async throws -> CoalescedStepResult
    func executeCoalescedStep(
        stepNumber: Int,
        speedMode: DiveSpeedMode,
        consecutiveNoEffect: Int,
        goalDoneThreshold: Double,
        allowDoneShortCircuit: Bool,
        watchPayload: (state: String, questions: [String: Any])?,
        chatMessagesWithPlaceholder: [[String: Any]],
        tools: [[String: Any]],
        maxTokens: Int,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> CoalescedStepResult
}

public extension FastHubBackend {
    func disconnect() {}
    func executeCoalescedStep(
        stepNumber: Int,
        speedMode: DiveSpeedMode,
        consecutiveNoEffect: Int,
        goalDoneThreshold: Double,
        allowDoneShortCircuit: Bool,
        watchPayload: (state: String, questions: [String: Any])?,
        chatMessagesWithPlaceholder: [[String: Any]],
        tools: [[String: Any]],
        maxTokens: Int,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> CoalescedStepResult {
        try await executeCoalescedStep(
            stepNumber: stepNumber,
            speedMode: speedMode,
            consecutiveNoEffect: consecutiveNoEffect,
            goalDoneThreshold: goalDoneThreshold,
            watchPayload: watchPayload,
            chatMessagesWithPlaceholder: chatMessagesWithPlaceholder,
            tools: tools,
            maxTokens: maxTokens,
            onEvent: onEvent
        )
    }
}

/// Persistent binary WebSocket client speaking `triplelindy-hub`'s zero-base64, single-RTT
/// coalesced protocol (`ws://<spark>:8792/ws/dive`) with automatic KV-bank pinning.
public final class HubGlitterClient: FastHubBackend, @unchecked Sendable {
    public let config: TripleLindyConfig
    private let wsURL: URL
    private let fallbackHTTP: GlitterClient
    private let session: URLSession

    private struct HubState {
        var task: URLSessionWebSocketTask?
        var receiveLoop: Task<Void, Never>?
        var connected: Bool = false
        var admitted: Bool = true
        var primaryBank: Int = 0
        var escalationBank: Int? = 1
        var activeClients: Int = 1
        var maxClients: Int = 3
        var capabilities: GlitterCapabilities = GlitterCapabilities()
        var pendingSimple: [String: CheckedContinuation<[String: Any], Error>] = [:]
        var pendingFrameAck: [UInt64: CheckedContinuation<Void, Error>] = [:]
        var pendingStep: [String: StepStreamHandler] = [:]
        var lastUploadedSeq: UInt64 = 0
    }

    private final class StepStreamHandler: @unchecked Sendable {
        let onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
        let continuation: CheckedContinuation<CoalescedStepResult, Error>
        var watchResponse: SystemOneResponse?
        var content = ""
        var reasoning = ""
        var finishReason = "stop"
        var timing = Q435bTiming()
        var toolAccum: [Int: (id: String, name: String, args: String)] = [:]
        var announcedTools: Set<Int> = []
        let startedAt = Date()

        init(
            onEvent: (@Sendable (Q435bStreamEvent) -> Void)?,
            continuation: CheckedContinuation<CoalescedStepResult, Error>
        ) {
            self.onEvent = onEvent
            self.continuation = continuation
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: HubState())

    public var assignedPrimaryBank: Int { state.withLock { $0.primaryBank } }
    public var assignedEscalationBank: Int? { state.withLock { $0.escalationBank } }
    public var activeHubClients: Int { state.withLock { $0.activeClients } }
    public var maxHubClients: Int { state.withLock { $0.maxClients } }

    public init(config: TripleLindyConfig, wsURL: URL, session: URLSession? = nil) {
        self.config = config
        self.wsURL = wsURL
        self.fallbackHTTP = GlitterClient(config: config, session: session)
        if let session {
            self.session = session
        } else {
            let sc = URLSessionConfiguration.default
            sc.timeoutIntervalForRequest = 60
            sc.timeoutIntervalForResource = 3600
            sc.waitsForConnectivity = false
            self.session = URLSession(configuration: sc)
        }
    }

    deinit {
        disconnect()
    }

    public func disconnect() {
        let (task, loop, simples, acks, steps) = state.withLock { s -> (
            URLSessionWebSocketTask?,
            Task<Void, Never>?,
            [CheckedContinuation<[String: Any], Error>],
            [CheckedContinuation<Void, Error>],
            [StepStreamHandler]
        ) in
            s.connected = false
            let t = s.task; s.task = nil
            let l = s.receiveLoop; s.receiveLoop = nil
            let sm = Array(s.pendingSimple.values); s.pendingSimple.removeAll()
            let ak = Array(s.pendingFrameAck.values); s.pendingFrameAck.removeAll()
            let st = Array(s.pendingStep.values); s.pendingStep.removeAll()
            return (t, l, sm, ak, st)
        }
        loop?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        for c in simples { c.resume(throwing: GlitterError.cancelled) }
        for c in acks { c.resume(throwing: GlitterError.cancelled) }
        for h in steps { h.continuation.resume(throwing: GlitterError.cancelled) }
    }

    private func ensureConnected() async throws -> URLSessionWebSocketTask {
        if let existing = state.withLock({ $0.connected ? $0.task : nil }) {
            return existing
        }

        var req = URLRequest(url: wsURL)
        if let key = config.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 24 * 1024 * 1024
        task.resume()

        let loop = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop(task: task)
        }
        state.withLock { s in
            s.task = task
            s.receiveLoop = loop
            s.connected = true
        }

        // Send `hello` handshake and receive our KV bank lease + Glitter capabilities!
        let welcome: [String: Any] = try await sendSimpleJSON([
            "type": "hello",
            "client_id": config.clientId,
            "mode": config.speedMode.rawValue,
        ], expectType: "welcome")

        let admitted = (welcome["admitted"] as? Bool) ?? true
        guard admitted else {
            disconnect()
            throw GlitterError.gpuBusy("GB10 hub at smooth-UX client capacity")
        }

        var caps = GlitterCapabilities()
        if let c = welcome["capabilities"] as? [String: Any] {
            caps.llm = (c["llm"] as? Bool) ?? false
            caps.scorer = (c["scorer"] as? Bool) ?? false
            caps.stt = (c["stt"] as? Bool) ?? false
            caps.tts = (c["tts"] as? Bool) ?? false
        }
        caps.device = (welcome["device"] as? String) ?? ""
        caps.weightArenaGiB = welcome["weight_arena_gib"] as? Double
        caps.memAvailGiB = welcome["mem_avail_gib"] as? Double
        if let loaded = welcome["loaded_sparkles"] as? [[String: Any]] {
            caps.loadedSparkles = loaded.compactMap { item in
                let arch = item["arch"] as? String ?? ""
                let name = item["name"] as? String ?? ""
                return name.isEmpty ? arch : "\(arch):\(name)"
            }
        }

        let finalCaps = caps
        state.withLock { s in
            s.admitted = admitted
            s.primaryBank = (welcome["primary_bank"] as? Int) ?? 0
            s.escalationBank = welcome["escalation_bank"] as? Int
            s.activeClients = (welcome["active_clients"] as? Int) ?? 1
            s.maxClients = (welcome["max_clients"] as? Int) ?? 3
            s.capabilities = finalCaps
        }

        return task
    }

    public func checkHealth() async throws -> GlitterCapabilities {
        _ = try await ensureConnected()
        return state.withLock { $0.capabilities }
    }

    /// Packs a raw binary frame (`0x01` + header + q4_jpeg + watch_jpeg) — zero Base64 bloat!
    /// Set `requestAck = false` (`flags = 0x01`) when pipelining immediately before a `step` message
    /// so the binary frame and JSON step fly back-to-back in ONE network RTT.
    public static func encodeBinaryFrame(
        seq: UInt64,
        actionFrame: CapturedFrame,
        watchFrame: CapturedFrame?,
        requestAck: Bool = true
    ) -> Data {
        let q4 = actionFrame.jpegData
        let watch = (watchFrame != nil && watchFrame!.jpegData != q4) ? watchFrame!.jpegData : Data()
        var out = Data(capacity: 22 + q4.count + watch.count)
        out.append(0x01) // magic
        out.append(requestAck ? 0x00 : 0x01) // flags (bit 0 = NO_ACK pipelined)
        var w = UInt16(clamping: actionFrame.width).bigEndian
        var h = UInt16(clamping: actionFrame.height).bigEndian
        var s = seq.bigEndian
        var q4Len = UInt32(q4.count).bigEndian
        var wLen = UInt32(watch.count).bigEndian
        withUnsafeBytes(of: &w) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &q4Len) { out.append(contentsOf: $0) }
        out.append(q4)
        withUnsafeBytes(of: &wLen) { out.append(contentsOf: $0) }
        if !watch.isEmpty {
            out.append(watch)
        }
        return out
    }

    public func pushBinaryFrame(
        seq: UInt64,
        actionFrame: CapturedFrame,
        watchFrame: CapturedFrame?,
        awaitAck: Bool = false
    ) async throws {
        let task = try await ensureConnected()
        let bin = Self.encodeBinaryFrame(seq: seq, actionFrame: actionFrame, watchFrame: watchFrame, requestAck: awaitAck)
        if awaitAck {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                state.withLock { $0.pendingFrameAck[seq] = cont }
                task.send(.data(bin)) { [weak self] err in
                    if let err {
                        if let c = self?.state.withLock({ $0.pendingFrameAck.removeValue(forKey: seq) }) {
                            c.resume(throwing: err)
                        }
                    }
                }
            }
        } else {
            // Pipelined single-RTT mode: enqueue binary frame directly onto TCP stream and
            // let the immediately following `step` JSON fly behind it without waiting for an ACK RTT.
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                task.send(.data(bin)) { err in
                    if let err {
                        cont.resume(throwing: err)
                    } else {
                        cont.resume(returning: ())
                    }
                }
            }
        }
        state.withLock { $0.lastUploadedSeq = seq }
    }

    public func warmQ435b(
        messages: [[String: Any]],
        tools: [[String: Any]],
        reasoningEffort: String,
        kvBank: Int
    ) async throws -> Q435bTiming {
        let t0 = Date()
        let reqId = UUID().uuidString
        let resp = try await sendSimpleJSON([
            "type": "warm",
            "req_id": reqId,
            "model": config.q435bModel,
            "messages": messages,
            "tools": tools,
            "reasoning_effort": reasoningEffort,
        ], expectType: "warm_result", key: reqId)
        let wallMs = Date().timeIntervalSince(t0) * 1000.0
        let body = (resp["body"] as? [String: Any]) ?? [:]
        let assigned = (resp["kv_bank"] as? Int) ?? kvBank
        return Self.parseTiming(root: body, wallMs: wallMs, defaultBank: assigned)
    }

    public func executeCoalescedStep(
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
        try await executeCoalescedStep(
            stepNumber: stepNumber,
            speedMode: speedMode,
            consecutiveNoEffect: consecutiveNoEffect,
            goalDoneThreshold: goalDoneThreshold,
            allowDoneShortCircuit: true,
            watchPayload: watchPayload,
            chatMessagesWithPlaceholder: chatMessagesWithPlaceholder,
            tools: tools,
            maxTokens: maxTokens,
            onEvent: onEvent
        )
    }

    public func executeCoalescedStep(
        stepNumber: Int,
        speedMode: DiveSpeedMode,
        consecutiveNoEffect: Int,
        goalDoneThreshold: Double,
        allowDoneShortCircuit: Bool,
        watchPayload: (state: String, questions: [String: Any])?,
        chatMessagesWithPlaceholder: [[String: Any]],
        tools: [[String: Any]],
        maxTokens: Int,
        onEvent: (@Sendable (Q435bStreamEvent) -> Void)?
    ) async throws -> CoalescedStepResult {
        let task = try await ensureConnected()
        let reqId = UUID().uuidString

        var chatObj: [String: Any] = [
            "model": config.q435bModel,
            "messages": chatMessagesWithPlaceholder,
            "max_tokens": maxTokens,
            "temperature": 0.1,
        ]
        if !tools.isEmpty {
            chatObj["tools"] = tools
            chatObj["tool_choice"] = "auto"
        }
        var payload: [String: Any] = [
            "type": "step",
            "req_id": reqId,
            "step": stepNumber,
            "speed_mode": speedMode.rawValue,
            "consecutive_no_effect": consecutiveNoEffect,
            "goal_done_threshold": goalDoneThreshold,
            "allow_done_short_circuit": allowDoneShortCircuit,
            "chat": chatObj,
        ]
        if let watchPayload {
            payload["watch"] = [
                "model": config.sparkscoreModel,
                "state": watchPayload.state,
                "questions": watchPayload.questions,
            ]
        }

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let jsonText = String(data: jsonData, encoding: .utf8) else {
            throw GlitterError.invalidResponse("Failed to encode hub step")
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CoalescedStepResult, Error>) in
                let handler = StepStreamHandler(onEvent: onEvent, continuation: cont)
                state.withLock { $0.pendingStep[reqId] = handler }
                task.send(.string(jsonText)) { [weak self] err in
                    if let err {
                        if let h = self?.state.withLock({ $0.pendingStep.removeValue(forKey: reqId) }) {
                            h.continuation.resume(throwing: err)
                        }
                    }
                }
            }
        } onCancel: {
            Task.detached { [weak self] in
                await self?.sendCancel(reqId: reqId)
            }
        }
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
        let res = try await executeCoalescedStep(
            stepNumber: 1,
            speedMode: reasoningEffort == "off" ? .turbo : .careful,
            consecutiveNoEffect: 0,
            goalDoneThreshold: 1.0,
            watchPayload: nil,
            chatMessagesWithPlaceholder: messages,
            tools: tools,
            maxTokens: maxTokens,
            onEvent: onEvent
        )
        return res.chatResponse ?? Q435bChatResponse()
    }

    public func interruptQ435b() async {
        await sendCancel(reqId: "")
    }

    private func sendCancel(reqId: String) async {
        guard let task = state.withLock({ $0.connected ? $0.task : nil }) else { return }
        if let data = try? JSONSerialization.data(withJSONObject: ["type": "cancel", "req_id": reqId]),
           let text = String(data: data, encoding: .utf8) {
            try? await task.send(.string(text))
        }
    }

    public func scoreSystemOne(
        state stateText: String,
        knowledge: String?,
        images: [String],
        remember: Bool,
        priority: String?,
        questions: [String: Any]
    ) async throws -> SystemOneResponse {
        let t0 = Date()
        let reqId = UUID().uuidString
        var body: [String: Any] = [
            "model": config.sparkscoreModel,
            "state": stateText,
            "remember": remember,
            "questions": questions,
        ]
        if let knowledge, !knowledge.isEmpty { body["knowledge"] = knowledge }
        if !images.isEmpty { body["images"] = images }
        if let priority, !priority.isEmpty { body["priority"] = priority }

        let resp = try await sendSimpleJSON([
            "type": "systemone",
            "req_id": reqId,
            "payload": body,
        ], expectType: "systemone_result", key: reqId)
        let status = (resp["status"] as? Int) ?? 200
        let obj = (resp["body"] as? [String: Any]) ?? [:]
        if status == 503 {
            throw GlitterError.gpuBusy((obj["error"] as? String) ?? "busy")
        }
        guard (200..<300).contains(status) else {
            throw GlitterError.httpError(statusCode: status, message: (obj["error"] as? String) ?? "HTTP \(status)")
        }
        return Self.parseSystemOne(obj: obj, wallMs: Date().timeIntervalSince(t0) * 1000.0, fallbackModel: config.sparkscoreModel)
    }

    public func transcribeAudio(wavData: Data) async throws -> String {
        try await fallbackHTTP.transcribeAudio(wavData: wavData)
    }

    public func synthesizeSpeech(text: String) async throws -> Data {
        try await fallbackHTTP.synthesizeSpeech(text: text)
    }

    // MARK: - Internal Transport Loop

    private func sendSimpleJSON(
        _ payload: [String: Any],
        expectType: String,
        key: String? = nil
    ) async throws -> [String: Any] {
        let task = state.withLock { $0.task }
        guard let task else { throw GlitterError.cancelled }
        let k = key ?? expectType
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let text = String(data: data, encoding: .utf8) else {
            throw GlitterError.invalidResponse("JSON encode failed")
        }
        return try await withCheckedThrowingContinuation { cont in
            state.withLock { $0.pendingSimple[k] = cont }
            task.send(.string(text)) { [weak self] err in
                if let err {
                    if let c = self?.state.withLock({ $0.pendingSimple.removeValue(forKey: k) }) {
                        c.resume(throwing: err)
                    }
                }
            }
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                switch msg {
                case let .string(text):
                    handleIncomingText(text)
                case let .data(data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleIncomingText(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                disconnect()
                return
            }
        }
    }

    private func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mtype = obj["type"] as? String else {
            return
        }
        let reqId = (obj["req_id"] as? String) ?? ""

        switch mtype {
        case "welcome":
            if let cont = state.withLock({ $0.pendingSimple.removeValue(forKey: "welcome") }) {
                cont.resume(returning: obj)
            }

        case "frame_ack":
            if let seqNum = obj["seq"] as? NSNumber {
                let seq = seqNum.uint64Value
                if let cont = state.withLock({ $0.pendingFrameAck.removeValue(forKey: seq) }) {
                    cont.resume(returning: ())
                }
            }

        case "warm_result", "systemone_result":
            if let cont = state.withLock({ $0.pendingSimple.removeValue(forKey: reqId) }) {
                cont.resume(returning: obj)
            }

        case "watch_result":
            if let h = state.withLock({ $0.pendingStep[reqId] }),
               let body = obj["body"] as? [String: Any] {
                h.watchResponse = Self.parseSystemOne(
                    obj: body,
                    wallMs: Date().timeIntervalSince(h.startedAt) * 1000.0,
                    fallbackModel: config.sparkscoreModel
                )
            }

        case "step_short_circuit":
            if let h = state.withLock({ $0.pendingStep.removeValue(forKey: reqId) }) {
                let reason = (obj["reason"] as? String) ?? "done"
                let qms = (obj["queue_ms"] as? Double) ?? 0
                h.continuation.resume(returning: CoalescedStepResult(
                    watchResponse: h.watchResponse,
                    shortCircuitReason: reason,
                    chatResponse: nil,
                    assignedKvBank: assignedPrimaryBank,
                    assignedEffort: "off",
                    queueMs: qms,
                    hubTotalMs: Date().timeIntervalSince(h.startedAt) * 1000.0
                ))
            }

        case "chat_chunk":
            guard let h = state.withLock({ $0.pendingStep[reqId] }),
                  let chunk = obj["chunk"] as? [String: Any] else { return }
            if chunk["usage"] != nil || chunk["timing"] != nil {
                let incoming = Self.parseTiming(
                    root: chunk,
                    wallMs: Date().timeIntervalSince(h.startedAt) * 1000.0,
                    defaultBank: assignedPrimaryBank
                )
                h.timing = Self.mergeTiming(base: h.timing, incoming: incoming)
            }
            if let choices = chunk["choices"] as? [[String: Any]], let first = choices.first {
                if let fr = first["finish_reason"] as? String, !fr.isEmpty {
                    h.finishReason = fr
                }
                if let delta = first["delta"] as? [String: Any] {
                    if let c = delta["content"] as? String, !c.isEmpty {
                        h.content += c
                        h.onEvent?(.contentDelta(c))
                    }
                    if let rc = delta["reasoning_content"] as? String, !rc.isEmpty {
                        h.reasoning += rc
                        h.onEvent?(.reasoningDelta(rc))
                    }
                    if let tcs = delta["tool_calls"] as? [[String: Any]] {
                        for tc in tcs {
                            let idx = (tc["index"] as? Int) ?? 0
                            var slot = h.toolAccum[idx] ?? (id: "call_\(idx)", name: "", args: "")
                            if let id = tc["id"] as? String, !id.isEmpty { slot.id = id }
                            if let fn = tc["function"] as? [String: Any] {
                                if let nm = fn["name"] as? String, !nm.isEmpty {
                                    slot.name += nm
                                    if h.announcedTools.insert(idx).inserted {
                                        h.onEvent?(.toolNameStarted(index: idx, name: slot.name))
                                    }
                                }
                                if let argFrag = fn["arguments"] as? String, !argFrag.isEmpty {
                                    slot.args += argFrag
                                }
                            }
                            h.toolAccum[idx] = slot
                        }
                    }
                }
            }

        case "step_done":
            if let h = state.withLock({ $0.pendingStep.removeValue(forKey: reqId) }) {
                let status = (obj["status"] as? Int) ?? 200
                let bank = (obj["kv_bank"] as? Int) ?? assignedPrimaryBank
                let effort = (obj["reasoning_effort"] as? String) ?? "off"
                let qms = (obj["queue_ms"] as? Double) ?? 0
                let hms = (obj["hub_total_ms"] as? Double) ?? Date().timeIntervalSince(h.startedAt) * 1000.0
                if !(200..<300).contains(status) {
                    let meta = obj["meta"] as? [String: Any]
                    h.continuation.resume(throwing: GlitterError.httpError(
                        statusCode: status,
                        message: (meta?["error"] as? String) ?? "Hub step failed"
                    ))
                    return
                }
                if let meta = obj["meta"] as? [String: Any] {
                    let incoming = Self.parseTiming(root: meta, wallMs: hms, defaultBank: bank)
                    h.timing = Self.mergeTiming(base: h.timing, incoming: incoming)
                }
                h.timing.kvBank = bank
                h.timing.wallMs = Date().timeIntervalSince(h.startedAt) * 1000.0

                let calls = h.toolAccum.keys.sorted().compactMap { k -> ParsedToolCall? in
                    guard let item = h.toolAccum[k], !item.name.isEmpty else { return nil }
                    return ParsedToolCall(id: item.id, name: item.name, argumentsJSON: item.args.isEmpty ? "{}" : item.args)
                }
                let chatResp = Q435bChatResponse(
                    content: h.content,
                    reasoningContent: h.reasoning,
                    toolCalls: calls,
                    finishReason: h.finishReason,
                    timing: h.timing
                )
                h.continuation.resume(returning: CoalescedStepResult(
                    watchResponse: h.watchResponse,
                    shortCircuitReason: nil,
                    chatResponse: chatResp,
                    assignedKvBank: bank,
                    assignedEffort: effort,
                    queueMs: qms,
                    hubTotalMs: hms
                ))
            }

        case "cancelled":
            if let h = state.withLock({ $0.pendingStep.removeValue(forKey: reqId) }) {
                h.continuation.resume(throwing: GlitterError.cancelled)
            }
            if let c = state.withLock({ $0.pendingSimple.removeValue(forKey: reqId) }) {
                c.resume(throwing: GlitterError.cancelled)
            }

        case "error":
            let errMsg = (obj["error"] as? String) ?? "Hub error"
            let code = (obj["code"] as? String) ?? ""
            let err: Error = code == "AT_UX_CAPACITY" ? GlitterError.gpuBusy(errMsg) : GlitterError.invalidResponse(errMsg)
            if let h = state.withLock({ $0.pendingStep.removeValue(forKey: reqId) }) {
                h.continuation.resume(throwing: err)
            }
            if let c = state.withLock({ $0.pendingSimple.removeValue(forKey: reqId) }) {
                c.resume(throwing: err)
            }

        default:
            break
        }
    }

    private static func parseTiming(root: [String: Any], wallMs: Double, defaultBank: Int) -> Q435bTiming {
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

    private static func mergeTiming(base: Q435bTiming, incoming: Q435bTiming) -> Q435bTiming {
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

    private static func parseSystemOne(obj: [String: Any], wallMs: Double, fallbackModel: String) -> SystemOneResponse {
        let model = (obj["model"] as? String) ?? fallbackModel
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
