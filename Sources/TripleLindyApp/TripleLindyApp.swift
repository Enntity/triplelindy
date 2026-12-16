// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import SwiftUI
import TripleLindyCore

@main
struct TripleLindyMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = TripleLindyAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class TripleLindyAppDelegate: NSObject, NSApplicationDelegate {
    private let voice = VoiceController()
    private lazy var engine: TripleLindyEngine = TripleLindyEngine(
        config: .loadSavedOrEnvironment(),
        onSpeak: { [weak self] text in
            self?.voice.speakLocal(text)
        }
    )
    private let pillController = FloatingPillController()
    private let overlayController = ScreenOverlayController()
    private let hotkey = GlobalHotkeyManager()
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        overlayController.attach(engine: engine)
        pillController.attach(engine: engine, voice: voice)

        engine.$activeDisplayBounds
            .receive(on: RunLoop.main)
            .sink { [weak self] bounds in
                self?.overlayController.syncFrame(to: bounds)
            }
            .store(in: &cancellables)

        hotkey.register(
            onFocus: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.engine.phase.isRunning {
                        self.engine.pauseForHumanTakeover(reason: "⌘⇧L")
                    } else {
                        self.pillController.toggleVisibilityAndFocus()
                    }
                }
            },
            onToggleVoice: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pillController.show()
                    self.toggleVoiceFromAnywhere()
                }
            }
        )

        // If Screen Recording or Accessibility was removed/unset, trigger macOS's standard prompt
        // so the signed TripleLindy app row is populated in System Settings ready to toggle ON.
        let perms = MacPermissions.currentStatus()
        if !perms.screenRecording {
            MacPermissions.requestScreenRecording()
        }
        if !perms.accessibility {
            MacPermissions.requestAccessibilityPrompt()
        }

        Task { @MainActor in
            _ = try? await engine.connectAndWarm()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey.unregister()
        voice.stopListening(commitPending: false)
        engine.stopAndReset()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "figure.pool.swim", accessibilityDescription: "TripleLindy")
            btn.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "TripleLindy (Glitter sparkscore + q435b)", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())

        let focusItem = NSMenuItem(title: "Focus Command Pill (⌘⇧L)", action: #selector(focusPill), keyEquivalent: "")
        focusItem.target = self
        menu.addItem(focusItem)

        let voiceItem = NSMenuItem(title: "Toggle Live Voice (⌘⇧M / ⌃⌥Space)", action: #selector(toggleVoiceMenu), keyEquivalent: "")
        voiceItem.target = self
        menu.addItem(voiceItem)

        let warmItem = NSMenuItem(title: "Reconnect & Warm Q435B Bank 0", action: #selector(reconnectAndWarm), keyEquivalent: "r")
        warmItem.target = self
        menu.addItem(warmItem)

        let clearItem = NSMenuItem(title: "Clear Screen Annotations", action: #selector(clearAnnotations), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let permItem = NSMenuItem(title: "Request macOS Permissions…", action: #selector(requestPermissions), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit TripleLindy", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    @objc private func focusPill() {
        pillController.toggleVisibilityAndFocus()
    }

    @objc private func toggleVoiceMenu() {
        pillController.show()
        toggleVoiceFromAnywhere()
    }

    private func toggleVoiceFromAnywhere() {
        if voice.isListening {
            voice.stopListening(commitPending: true)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let perms = await MacPermissions.requestVoicePermissions()
            guard perms.mic && perms.speech else {
                self.voice.setError(
                    !perms.mic
                        ? "Microphone permission required in System Settings > Privacy & Security > Microphone."
                        : "Speech Recognition permission required in System Settings > Privacy & Security > Speech Recognition."
                )
                return
            }
            self.voice.startListening(
                onPartial: { [weak self] partial in
                    self?.engine.handlePartialSpeech(partial)
                },
                onFinal: { [weak self] finalText in
                    self?.engine.startGoal(finalText)
                }
            )
        }
    }

    @objc private func reconnectAndWarm() {
        Task { @MainActor in
            _ = try? await engine.connectAndWarm()
        }
    }

    @objc private func clearAnnotations() {
        engine.clearAnnotations()
    }

    @objc private func requestPermissions() {
        MacPermissions.requestScreenRecording()
        MacPermissions.requestAccessibilityPrompt()
        Task {
            _ = await MacPermissions.requestVoicePermissions()
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
