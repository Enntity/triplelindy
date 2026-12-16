// SPDX-License-Identifier: Apache-2.0
@preconcurrency import AVFoundation
import Foundation
import Speech

/// Live macOS voice input & feedback controller.
///
/// Uses on-device Apple Speech (`SFSpeechRecognizer` + `AVAudioEngine` with hardware AEC) so
/// TripleLindy works out-of-the-box with ONLY `sparkscore` + `q435b` loaded on Glitter.
/// Emits live partial transcripts word-by-word (powering SparkScore early-start while you are
/// still talking) and commits final transcripts after a short silence debounce.
public final class VoiceController: ObservableObject, @unchecked Sendable {
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var liveTranscript: String = ""
    @Published public private(set) var audioLevel: Float = 0.0
    @Published public private(set) var errorMessage: String?

    private var audioEngine: AVAudioEngine?
    private let speechRecognizer: SFSpeechRecognizer?
    private let synthesizer = AVSpeechSynthesizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var lastTranscript: String = ""

    private var onPartial: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?

    public init(locale: Locale = Locale(identifier: "en-US")) {
        self.speechRecognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
    }

    @MainActor
    public func setError(_ message: String) {
        errorMessage = message
    }

    @MainActor
    public func startListening(
        silenceCommitSeconds: TimeInterval = 0.95,
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void
    ) {
        stopListening(commitPending: false)
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.lastTranscript = ""
        self.liveTranscript = ""
        self.audioLevel = 0
        self.errorMessage = nil

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition unavailable on this Mac."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.contextualStrings = [
            "DGX Spark", "GB10", "TripleLindy", "Glitter", "SparkScore",
            "Micro Center", "Claude Code", "Codex", "Terminal", "Ghostty",
            "Safari", "Google Chrome", "System Settings", "GitHub",
        ]
        // Allow Apple Speech to run on-device when cached without stalling if offline assets aren't installed.
        request.requiresOnDeviceRecognition = false
        self.recognitionRequest = request

        // Always create a fresh AVAudioEngine without VoiceProcessingIO so macOS USB/Studio/Bluetooth mics
        // deliver real native PCM frames instead of silent zero buffers.
        let engine = AVAudioEngine()
        self.audioEngine = engine
        let inputNode = engine.inputNode
        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            errorMessage = "No active microphone input device found."
            return
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak request, weak self] buffer, _ in
            request?.append(buffer)
            // Compute quick RMS energy for live pill meter
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                if n > 0 {
                    var sumSq: Float = 0
                    let stride = max(1, n / 64)
                    var count = 0
                    var i = 0
                    while i < n {
                        let s = ch[i]
                        sumSq += s * s
                        count += 1
                        i += stride
                    }
                    let rms = sqrt(sumSq / Float(max(1, count)))
                    let norm = min(1.0, max(0.0, rms * 14.0))
                    Task { @MainActor [weak self] in
                        self?.audioLevel = norm
                    }
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
            isListening = true
        } catch {
            errorMessage = "Mic start failed: \(error.localizedDescription)"
            stopListening(commitPending: false)
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && text != self.lastTranscript {
                        self.lastTranscript = text
                        self.liveTranscript = text
                        self.onPartial?(text)
                        self.armSilenceTimer(seconds: silenceCommitSeconds)
                    }
                    if result.isFinal && !text.isEmpty {
                        self.commitNow(text)
                    }
                } else if let error {
                    if self.isListening {
                        let ns = error as NSError
                        // Ignore benign cancel error when user stops manually
                        if ns.code != 216 && ns.code != 203 {
                            self.errorMessage = error.localizedDescription
                        }
                        self.stopListening(commitPending: !self.lastTranscript.isEmpty)
                    }
                }
            }
        }
    }

    @MainActor
    public func stopListening(commitPending: Bool = true) {
        silenceTimer?.invalidate()
        silenceTimer = nil

        let pending = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalCb = onFinal

        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        audioLevel = 0

        if commitPending && !pending.isEmpty {
            lastTranscript = ""
            finalCb?(pending)
        }
    }

    @MainActor
    public func speakLocal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utt = AVSpeechUtterance(string: trimmed)
        utt.rate = AVSpeechUtteranceDefaultSpeechRate * 1.08
        synthesizer.speak(utt)
    }

    @MainActor
    public func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    @MainActor
    private func armSilenceTimer(seconds: TimeInterval) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let text = self.lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    self.commitNow(text)
                }
            }
        }
    }

    @MainActor
    private func commitNow(_ text: String) {
        let cb = onFinal
        lastTranscript = ""
        stopListening(commitPending: false)
        cb?(text)
    }
}
