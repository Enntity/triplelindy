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
    @Published public private(set) var errorMessage: String?

    private let audioEngine = AVAudioEngine()
    private let speechRecognizer: SFSpeechRecognizer?
    private let synthesizer = AVSpeechSynthesizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var lastTranscript: String = ""

    private var onPartial: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?

    public init(locale: Locale = Locale(identifier: "en-US")) {
        self.speechRecognizer = SFSpeechRecognizer(locale: locale)
    }

    @MainActor
    public func startListening(
        silenceCommitSeconds: TimeInterval = 0.85,
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void
    ) {
        stopListening(commitPending: false)
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.lastTranscript = ""
        self.liveTranscript = ""
        self.errorMessage = nil

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition unavailable on this Mac."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        let inputNode = audioEngine.inputNode
        try? inputNode.setVoiceProcessingEnabled(true)
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            errorMessage = "No active microphone input format."
            return
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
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
                        self.errorMessage = error.localizedDescription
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

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false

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
