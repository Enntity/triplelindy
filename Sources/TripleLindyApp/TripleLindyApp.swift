// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import SwiftUI
import TripleLindyCore

@main
struct TripleLindyMain {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--diag-dump"), idx + 1 < args.count {
            let outDir = args[idx + 1]
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                await runDiagnosticCaptureDump(outDir: outDir)
                exit(0)
            }
            app.run()
            return
        }
        let app = NSApplication.shared
        let delegate = TripleLindyAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private static func runDiagnosticCaptureDump(outDir: String) async {
        let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let cap = MacScreenCapture()
        let ax = MacAccessibilityInspector()
        var report: [String] = []
        report.append("AXIsProcessTrusted=\(MacPermissions.currentStatus().accessibility)")
        report.append("ScreenRecordingPreflight=\(MacPermissions.currentStatus().screenRecording)")
        if let fovea = cap.activeWindowFovea(padding: 32) {
            report.append("ActiveWindowFovea app=\(fovea.appName) rect=\(fovea.rect) disp=\(fovea.displayBounds)")
        } else {
            report.append("ActiveWindowFovea=nil")
        }

        // Find topmost Chrome/Safari/normal window for deterministic fovea check even when invoked from terminal
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let infoList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var sampleWin: (rect: CGRect, app: String)? = nil
        for e in infoList {
            let pid = (e[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let layer = (e[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            let owner = (e[kCGWindowOwnerName as String] as? String) ?? ""
            if pid != ownPID, layer == 0,
               let bd = e[kCGWindowBounds as String] as? NSDictionary,
               let r = CGRect(dictionaryRepresentation: bd),
               r.width >= 320, r.height >= 220 {
                if owner.lowercased().contains("chrome") || owner.lowercased().contains("safari") {
                    sampleWin = (r, owner)
                    break
                }
            }
        }

        do {
            // 1. One-shot FULL
            let fullShot = try await cap.captureDualScale(actionMaxWidth: 1024, actionQuality: 0.78, watchMaxWidth: 512, watchQuality: 0.65, focusRect: nil, focusedAppName: "")
            try? fullShot.actionFrame.jpegData.write(to: dirURL.appendingPathComponent("diag_full_shot.jpg"))
            report.append("FULL_SHOT \(fullShot.actionFrame.width)x\(fullShot.actionFrame.height) bounds=\(fullShot.actionFrame.displayBounds) full=\(fullShot.actionFrame.fullDisplayBounds) stream=\(fullShot.timing.usedContinuousStream)")

            // 2. Start SCStream and capture FULL via SCStream
            await cap.startStreamIfSupported(maxWidth: 1280)
            try? await Task.sleep(nanoseconds: 250_000_000)
            let fullStream = try await cap.captureDualScale(actionMaxWidth: 1024, actionQuality: 0.78, watchMaxWidth: 512, watchQuality: 0.65, focusRect: nil, focusedAppName: "")
            try? fullStream.actionFrame.jpegData.write(to: dirURL.appendingPathComponent("diag_full_stream.jpg"))
            report.append("FULL_STREAM \(fullStream.actionFrame.width)x\(fullStream.actionFrame.height) bounds=\(fullStream.actionFrame.displayBounds) stream=\(fullStream.timing.usedContinuousStream)")

            // 3. FOVEA via SCStream (updateConfiguration) AND one-shot
            if let sw = sampleWin {
                let disp = fullShot.actionFrame.fullDisplayBounds
                var padded = sw.rect.insetBy(dx: -32, dy: -32)
                if padded.minY - disp.minY <= 48 {
                    let d = padded.minY - disp.minY
                    padded.origin.y = disp.minY
                    padded.size.height += d
                }
                let focusRect = padded.intersection(disp).integral
                let fovStream = try await cap.captureDualScale(actionMaxWidth: 896, actionQuality: 0.78, watchMaxWidth: 448, watchQuality: 0.65, focusRect: focusRect, focusedAppName: sw.app)
                try? fovStream.actionFrame.jpegData.write(to: dirURL.appendingPathComponent("diag_fovea_stream.jpg"))
                report.append("FOVEA_STREAM app=\(sw.app) win=\(sw.rect) focus=\(focusRect) img=\(fovStream.actionFrame.width)x\(fovStream.actionFrame.height) bounds=\(fovStream.actionFrame.displayBounds) isFov=\(fovStream.actionFrame.isFoveated) stream=\(fovStream.timing.usedContinuousStream)")

                await cap.stopStream()
                let fovShot = try await cap.captureDualScale(actionMaxWidth: 896, actionQuality: 0.78, watchMaxWidth: 448, watchQuality: 0.65, focusRect: focusRect, focusedAppName: sw.app)
                try? fovShot.actionFrame.jpegData.write(to: dirURL.appendingPathComponent("diag_fovea_shot.jpg"))
                report.append("FOVEA_SHOT app=\(sw.app) focus=\(focusRect) img=\(fovShot.actionFrame.width)x\(fovShot.actionFrame.height) bounds=\(fovShot.actionFrame.displayBounds) isFov=\(fovShot.actionFrame.isFoveated) stream=\(fovShot.timing.usedContinuousStream)")

                let axCtx = await ax.inspect(displayBounds: focusRect)
                report.append("AX frontmost=\(axCtx.frontmostApp) title=\(axCtx.windowTitle) count=\(axCtx.elements.count)")
                for el in axCtx.elements.prefix(12) {
                    report.append("  AX [\(el.role)] \"\(el.title)\" @ (\(el.normX), \(el.normY))")
                }
            }
            await cap.stopStream()
        } catch {
            report.append("DIAG_ERROR: \(error.localizedDescription)")
        }
        let text = report.joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: dirURL.appendingPathComponent("diag_report.txt"))
        print(text)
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
