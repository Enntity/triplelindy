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

        hotkey.registerControlSpace { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.engine.phase.isRunning {
                    self.engine.pauseForHumanTakeover(reason: "Control+Space")
                } else {
                    self.pillController.toggleVisibilityAndFocus()
                }
            }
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

        let focusItem = NSMenuItem(title: "Focus Command Pill (⌥Space / ⌃Space)", action: #selector(focusPill), keyEquivalent: "")
        focusItem.target = self
        menu.addItem(focusItem)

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
