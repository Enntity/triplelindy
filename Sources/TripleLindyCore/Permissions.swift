// SPDX-License-Identifier: Apache-2.0
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Speech

/// Snapshot of macOS TCC permissions needed by TripleLindy.
public struct MacPermissionStatus: Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var microphone: Bool
    public var speechRecognition: Bool

    public init(
        screenRecording: Bool,
        accessibility: Bool,
        microphone: Bool,
        speechRecognition: Bool
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
        self.speechRecognition = speechRecognition
    }

    public var readyForDesktopControl: Bool {
        screenRecording && accessibility
    }

    public var readyForVoice: Bool {
        microphone && speechRecognition
    }
}

/// Checks and requests macOS permissions cleanly without ever bypassing system controls.
public enum MacPermissions {
    public static func currentStatus() -> MacPermissionStatus {
        let screen = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        return MacPermissionStatus(
            screenRecording: screen,
            accessibility: ax,
            microphone: mic,
            speechRecognition: speech
        )
    }

    @discardableResult
    public static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @discardableResult
    public static func requestAccessibilityPrompt() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public static func requestVoicePermissions() async -> (mic: Bool, speech: Bool) {
        let micGranted: Bool = await withCheckedContinuation { cont in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                cont.resume(returning: true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            default:
                cont.resume(returning: false)
            }
        }

        let speechGranted: Bool = await withCheckedContinuation { cont in
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized:
                cont.resume(returning: true)
            case .notDetermined:
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status == .authorized)
                }
            default:
                cont.resume(returning: false)
            }
        }

        return (micGranted, speechGranted)
    }
}
