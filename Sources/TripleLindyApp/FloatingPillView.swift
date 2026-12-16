// SPDX-License-Identifier: Apache-2.0
import AppKit
import SwiftUI
import TripleLindyCore

/// Non-activating top-center floating panel (`sharingType = .none`) that never steals focus
/// from the app being controlled unless the user explicitly clicks the command bar.
final class FloatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PillFocusBridge: ObservableObject {
    @Published var focusTrigger: Int = 0
}

@MainActor
final class FloatingPillController {
    private var panel: FloatingPillPanel?
    private let focusBridge = PillFocusBridge()

    func attach(engine: TripleLindyEngine, voice: VoiceController) {
        let p = FloatingPillPanel(
            contentRect: CGRect(x: 0, y: 0, width: 540, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.sharingType = .none
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let root = FloatingPillView(
            engine: engine,
            voice: voice,
            focusBridge: focusBridge,
            onRequestResize: { [weak p] size in
                guard let p else { return }
                Self.repositionTopCenter(panel: p, size: size)
            }
        )
        let host = NSHostingView(rootView: root)
        p.contentView = host
        Self.repositionTopCenter(panel: p, size: CGSize(width: 560, height: 64))
        p.orderFrontRegardless()
        self.panel = p
    }

    func toggleVisibilityAndFocus() {
        guard let panel else { return }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        focusBridge.focusTrigger &+= 1
    }

    func show() {
        panel?.orderFrontRegardless()
    }

    private static func repositionTopCenter(panel: NSPanel, size: CGSize) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - size.width * 0.5
        let y = visible.maxY - size.height - 10
        panel.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: true, animate: false)
    }
}

struct FloatingPillView: View {
    @ObservedObject var engine: TripleLindyEngine
    @ObservedObject var voice: VoiceController
    @ObservedObject var focusBridge: PillFocusBridge
    let onRequestResize: (CGSize) -> Void

    @FocusState private var isCommandFocused: Bool
    @State private var commandText: String = ""
    @State private var showDrawer: Bool = false
    @State private var glitterURLText: String = ""
    @State private var sparkscoreURLText: String = ""
    @State private var permissions = MacPermissions.currentStatus()

    var body: some View {
        VStack(spacing: 8) {
            // Primary compact Skydive-style top-center capsule
            HStack(spacing: 10) {
                statusDot

                if engine.phase.isRunning {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(engine.phase.statusLabel)
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if let t = engine.lastQ435bTiming, t.tokPerSec > 0 {
                            Text(liveMetricsLine(q: t, s: engine.lastSparkScoreTiming))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if voice.isListening {
                    HStack(spacing: 8) {
                        // Live mic energy bar so you immediately see audio flowing
                        HStack(spacing: 2) {
                            ForEach(0..<4, id: \.self) { idx in
                                let threshold = Float(idx) * 0.22
                                let lit = voice.audioLevel > threshold
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(lit ? Color.pink : Color.white.opacity(0.20))
                                    .frame(width: 3, height: lit ? CGFloat(8 + idx * 3) : 6)
                            }
                        }
                        .animation(.easeOut(duration: 0.08), value: voice.audioLevel)
                        Text(voice.liveTranscript.isEmpty ? "Listening… speak now" : voice.liveTranscript)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(voice.liveTranscript.isEmpty ? .white.opacity(0.75) : .white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    TextField(
                        "Type (⌘⇧L) or speak (⌘⇧M)…",
                        text: $commandText
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .focused($isCommandFocused)
                    .onSubmit(submitCommand)
                    .frame(maxWidth: .infinity)
                }

                // Live Mic toggle
                Button(action: toggleVoice) {
                    Image(systemName: voice.isListening ? "waveform.circle.fill" : "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(voice.isListening ? Color.pink : Color.white.opacity(0.88))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(voice.isListening ? Color.pink.opacity(0.22) : Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .help("Toggle live voice input")

                if engine.phase.isRunning {
                    Button(action: { engine.pauseForHumanTakeover(reason: "Stop button") }) {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.red.opacity(0.85)))
                    }
                    .buttonStyle(.plain)
                    .help("Stop immediately (Esc or move mouse)")
                } else {
                    Button(action: submitCommand) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(commandText.trimmingCharacters(in: .whitespaces).isEmpty ? Color.white.opacity(0.35) : Color.cyan)
                    }
                    .buttonStyle(.plain)
                    .disabled(commandText.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                // Expand HUD / telemetry / settings drawer
                Button(action: { showDrawer.toggle() }) {
                    Image(systemName: showDrawer ? "chevron.up" : "gauge.with.dots.needle.67percent")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Toggle Glitter telemetry & settings")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(Color.black.opacity(0.58)))
                    .overlay(
                        Capsule().stroke(
                            engine.phase.isRunning ? Color.cyan.opacity(0.75) : Color.white.opacity(0.18),
                            lineWidth: 1.2
                        )
                    )
            )
            .shadow(color: .black.opacity(0.38), radius: 14, y: 6)

            // Inline SparkScore confirmation banner
            if case let .awaitingConfirmation(prompt) = engine.phase {
                HStack(spacing: 10) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(prompt.action.shortDescription)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(prompt.reason)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Spacer()
                    Button("Deny") {
                        engine.resolvePendingConfirmation(approved: false)
                    }
                    .buttonStyle(.bordered)
                    Button("Allow") {
                        engine.resolvePendingConfirmation(approved: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.black.opacity(0.86))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.7), lineWidth: 1))
                )
            }

            // Voice / permission error toast if mic or speech fails
            if !showDrawer, let vErr = voice.errorMessage, !vErr.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "mic.slash.fill").foregroundStyle(.pink)
                    Text(vErr)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                    Spacer()
                    Button("Perms") {
                        Task { _ = await MacPermissions.requestVoicePermissions() }
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.84))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.pink.opacity(0.5), lineWidth: 1))
                )
            }

            // Status toast for completed / paused / error / user input needed when drawer is closed
            if !showDrawer, shouldShowBanner {
                HStack(spacing: 8) {
                    Text(engine.phase.statusLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                    Spacer()
                    if !engine.activeAnnotations.isEmpty {
                        Button("Clear marks") { engine.clearAnnotations() }
                            .font(.system(size: 11))
                            .buttonStyle(.bordered)
                    }
                    Button("Dismiss") { engine.stopAndReset() }
                        .font(.system(size: 11))
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.80))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 1))
                )
            }

            // Expandable Glitter Three-Board Telemetry + Config Drawer
            if showDrawer {
                drawerView
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .preferredColorScheme(.dark)
        .onAppear {
            glitterURLText = engine.config.effectiveHubURL?.absoluteString ?? engine.config.glitterURL.absoluteString
            sparkscoreURLText = engine.config.sparkscoreURLOverride?.absoluteString ?? ""
            permissions = MacPermissions.currentStatus()
            updatePanelSize()
        }
        .onChange(of: showDrawer) { _, _ in updatePanelSize() }
        .onChange(of: engine.phase) { _, _ in updatePanelSize() }
        .onChange(of: voice.errorMessage) { _, _ in updatePanelSize() }
        .onChange(of: focusBridge.focusTrigger) { _, _ in
            isCommandFocused = true
        }
    }

    private var shouldShowBanner: Bool {
        switch engine.phase {
        case .completed, .pausedByUser, .needsUserInput, .failed:
            return true
        default:
            return false
        }
    }

    private var statusDot: some View {
        let color: Color = {
            if voice.isListening { return .pink }
            switch engine.phase {
            case .idle: return engine.isConnected ? .cyan : .gray
            case .warming: return .yellow
            case .listening: return .pink
            case .acting: return .mint
            case .awaitingConfirmation: return .orange
            case .pausedByUser: return .yellow
            case .needsUserInput: return .purple
            case .completed: return .green
            case .failed: return .red
            }
        }()
        return ZStack {
            Circle()
                .fill(color.opacity(0.28))
                .frame(width: 18, height: 18)
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)
        }
    }

    private var drawerView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Board status badges
            HStack(spacing: 8) {
                boardChip(
                    title: "SparkScore",
                    active: engine.capabilities.scorer,
                    detail: engine.lastSparkScoreTiming.map { String(format: "%.0f ms", $0.engineMs > 0 ? $0.engineMs : $0.wallMs) } ?? "d3-ultra"
                )
                boardChip(
                    title: "Q435B",
                    active: engine.capabilities.llm,
                    detail: engine.lastQ435bTiming.map {
                        $0.tokPerSec > 0 ? String(format: "%.1f tok/s B%d", $0.tokPerSec, $0.kvBank) : "Bank \($0.kvBank)"
                    } ?? "B\(engine.assignedPrimaryBank)"
                )
                if engine.config.effectiveHubURL != nil {
                    boardChip(
                        title: "Hub",
                        active: engine.isConnected,
                        detail: "B\(engine.assignedPrimaryBank) · \(engine.hubActiveClients)/3"
                    )
                }
                Spacer()
                Picker("", selection: Binding(
                    get: { engine.config.speedMode },
                    set: { mode in
                        engine.config.speedMode = mode
                        try? engine.config.save()
                    }
                )) {
                    ForEach(DiveSpeedMode.allCases, id: \.self) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 205)
            }

            // Connection bar (accepts ws://spark:8792/ws/dive binary Hub OR http://spark:8791 direct)
            HStack(spacing: 6) {
                TextField("Hub ws://spark:8792/ws/dive or http://spark:8791", text: $glitterURLText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                TextField("SparkScore URL (optional)", text: $sparkscoreURLText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(width: 165)
                Button("Connect") {
                    applyConnectionSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            // Feature toggles & permissions
            HStack(spacing: 10) {
                Toggle("Dry run", isOn: Binding(
                    get: { engine.config.dryRun },
                    set: { engine.config.dryRun = $0; try? engine.config.save() }
                ))
                Toggle("Safety", isOn: Binding(
                    get: { engine.config.enableSafetyGate },
                    set: { engine.config.enableSafetyGate = $0; try? engine.config.save() }
                ))
                Toggle("Early start", isOn: Binding(
                    get: { engine.config.enableEarlyStart },
                    set: { engine.config.enableEarlyStart = $0; try? engine.config.save() }
                ))
                Toggle("Fovea", isOn: Binding(
                    get: { engine.config.enableFoveatedCapture },
                    set: { engine.config.enableFoveatedCapture = $0; try? engine.config.save() }
                ))
                Spacer()
                if !permissions.readyForDesktopControl {
                    Button("Grant macOS Perms") {
                        MacPermissions.requestScreenRecording()
                        MacPermissions.requestAccessibilityPrompt()
                        permissions = MacPermissions.currentStatus()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
            }
            .font(.system(size: 11))

            // Recent step trace
            if !engine.trace.isEmpty {
                Divider().opacity(0.25)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(engine.trace.suffix(6)) { entry in
                            HStack(spacing: 6) {
                                Text("#\(entry.step)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.cyan)
                                Text("B\(entry.bankUsed)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(entry.bankUsed == 0 ? Color.mint.opacity(0.2) : Color.orange.opacity(0.25)))
                                Text(entry.actionDescription)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                                Spacer()
                                if let q = entry.q435bTiming, q.tokPerSec > 0 {
                                    Text(String(format: "%.0f tok/s", q.tokPerSec))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.65))
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 115)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.86))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.15), lineWidth: 1))
        )
    }

    private func boardChip(title: String, active: Bool, detail: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(active ? Color.green : Color.gray)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
            Text(detail)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.7))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(0.08)))
    }

    private func liveMetricsLine(q: Q435bTiming, s: SparkScoreTiming?) -> String {
        var parts: [String] = [
            String(format: "q435b %.0f tok/s", q.tokPerSec),
            "B\(q.kvBank)",
        ]
        if q.cacheHitPercent > 0 {
            parts.append(String(format: "kv %.0f%%", q.cacheHitPercent))
        }
        if q.dflash2AvgAccept > 0 {
            parts.append(String(format: "df2 %.1fx", q.dflash2AvgAccept))
        }
        if let s, s.engineMs > 0 || s.wallMs > 0 {
            parts.append(String(format: "score %.0fms", s.engineMs > 0 ? s.engineMs : s.wallMs))
        }
        return parts.joined(separator: " · ")
    }

    private func submitCommand() {
        let text = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        commandText = ""
        engine.startGoal(text)
    }

    private func toggleVoice() {
        if voice.isListening {
            voice.stopListening(commitPending: true)
            return
        }
        Task {
            let perms = await MacPermissions.requestVoicePermissions()
            guard perms.mic && perms.speech else {
                voice.setError(
                    !perms.mic
                        ? "Microphone permission required in System Settings > Privacy & Security > Microphone."
                        : "Speech Recognition permission required in System Settings > Privacy & Security > Speech Recognition."
                )
                return
            }
            voice.startListening(
                onPartial: { partial in
                    engine.handlePartialSpeech(partial)
                },
                onFinal: { finalText in
                    engine.startGoal(finalText)
                }
            )
        }
    }

    private func applyConnectionSettings() {
        var cfg = engine.config
        let trimmed = glitterURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: trimmed), let scheme = u.scheme?.lowercased() {
            if scheme == "ws" || scheme == "wss" {
                cfg.hubURLOverride = u
                if let host = u.host, let httpFallback = URL(string: "http://\(host):8791") {
                    cfg.glitterURL = httpFallback
                }
            } else {
                cfg.hubURLOverride = nil
                cfg.glitterURL = u
            }
        }
        let scTrim = sparkscoreURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if scTrim.isEmpty {
            cfg.sparkscoreURLOverride = nil
        } else if let su = URL(string: scTrim), su.scheme != nil {
            cfg.sparkscoreURLOverride = su
        }
        engine.updateConfig(cfg)
        try? cfg.save()
        Task {
            _ = try? await engine.connectAndWarm()
        }
    }

    private func updatePanelSize() {
        var height: CGFloat = 64
        if case .awaitingConfirmation = engine.phase {
            height += 68
        } else if !showDrawer && (shouldShowBanner || (voice.errorMessage != nil && !(voice.errorMessage?.isEmpty ?? true))) {
            height += 48
        }
        if showDrawer {
            height += engine.trace.isEmpty ? 156 : 274
        }
        onRequestResize(CGSize(width: 580, height: height))
    }
}
