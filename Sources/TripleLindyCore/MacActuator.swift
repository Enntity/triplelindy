// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import CoreGraphics
import Foundation
import os

/// Magic value stamped onto `CGEventField.eventSourceUserData` for every synthetic event generated
/// by TripleLindy so `TakeoverMonitor` can distinguish human mouse movement from our own actions.
public let TripleLindySyntheticEventTag: Int64 = 0x544C_494E_4459_0001

/// Executes concrete macOS actions on the desktop.
public protocol DesktopActuator: Sendable {
    func execute(
        action: ComputerAction,
        displayBounds: CGRect,
        dryRun: Bool
    ) async throws -> String
}

public enum ActuatorError: Error, LocalizedError, Sendable {
    case accessibilityDenied
    case invalidURL(String)
    case appNotFound(String)
    case eventCreationFailed

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Desktop control permission is required to click and type. Enable TripleLindy in System Settings > Privacy & Security > Device Control and Data Access (Accessibility on earlier macOS)."
        case let .invalidURL(u):
            return "Invalid URL: \(u)"
        case let .appNotFound(name):
            return "No macOS app bundle named \"\(name)\" found. If it is a CLI tool (like claude), call open(\"Terminal\") and run it, or press key(\"cmd+space\") for Spotlight."
        case .eventCreationFailed:
            return "Failed to create macOS CGEvent."
        }
    }
}

/// Micro-optimized native macOS `CGEvent` + `NSWorkspace` desktop actuator:
/// - Reuses a single pre-allocated `CGEventSource` (no per-event HID source allocation)
/// - Crisp 14 ms click cadence (5 ms move settle + 9 ms down/up)
/// - 16-UTF16-unit batched Unicode keyboard injection (~30× faster than char-by-char)
/// - Fast `NSRunningApplication.activate()` cache (<1 ms app switches when already open)
/// - Smooth 8-step ease-in-out drags (56 ms).
public final class MacActuator: DesktopActuator, @unchecked Sendable {
    private let sharedSource: CGEventSource?
    private let appURLCache = OSAllocatedUnfairLock(initialState: [String: URL]())

    private static let keyCodeTable: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space), " ": CGKeyCode(kVK_Space),
        "backspace": CGKeyCode(kVK_Delete), "delete": CGKeyCode(kVK_Delete),
        "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "esc": CGKeyCode(kVK_Escape), "escape": CGKeyCode(kVK_Escape),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
        "minus": CGKeyCode(kVK_ANSI_Minus), "-": CGKeyCode(kVK_ANSI_Minus),
        "equal": CGKeyCode(kVK_ANSI_Equal), "=": CGKeyCode(kVK_ANSI_Equal),
        "leftbracket": CGKeyCode(kVK_ANSI_LeftBracket), "[": CGKeyCode(kVK_ANSI_LeftBracket),
        "rightbracket": CGKeyCode(kVK_ANSI_RightBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        "semicolon": CGKeyCode(kVK_ANSI_Semicolon), ";": CGKeyCode(kVK_ANSI_Semicolon),
        "quote": CGKeyCode(kVK_ANSI_Quote), "'": CGKeyCode(kVK_ANSI_Quote),
        "comma": CGKeyCode(kVK_ANSI_Comma), ",": CGKeyCode(kVK_ANSI_Comma),
        "period": CGKeyCode(kVK_ANSI_Period), ".": CGKeyCode(kVK_ANSI_Period),
        "slash": CGKeyCode(kVK_ANSI_Slash), "/": CGKeyCode(kVK_ANSI_Slash),
        "backslash": CGKeyCode(kVK_ANSI_Backslash), "\\": CGKeyCode(kVK_ANSI_Backslash),
        "grave": CGKeyCode(kVK_ANSI_Grave), "`": CGKeyCode(kVK_ANSI_Grave),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3),
        "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6),
        "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9),
        "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12),
    ]

    public init() {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = TripleLindySyntheticEventTag
        self.sharedSource = src
    }

    public func execute(
        action: ComputerAction,
        displayBounds: CGRect,
        dryRun: Bool
    ) async throws -> String {
        if dryRun {
            return "[dry-run] \(action.shortDescription)"
        }

        switch action {
        case let .click(x, y, button, clicks, label):
            try ensureAccessibility()
            let pt = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(x), y: Double(y), displayBounds: displayBounds
            )
            try await performClick(at: pt, rightButton: button == "right", clickCount: clicks)
            return label.isEmpty
                ? "Clicked (\(x), \(y)) -> (\(Int(pt.x)), \(Int(pt.y)))"
                : "Clicked \"\(label)\" at (\(x), \(y))"

        case let .move(x, y):
            try ensureAccessibility()
            let pt = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(x), y: Double(y), displayBounds: displayBounds
            )
            postMouse(type: .mouseMoved, at: pt, button: .left)
            return "Moved cursor to (\(x), \(y))"

        case let .drag(fx, fy, tx, ty):
            try ensureAccessibility()
            let start = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(fx), y: Double(fy), displayBounds: displayBounds
            )
            let end = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(tx), y: Double(ty), displayBounds: displayBounds
            )
            try await performDrag(from: start, to: end)
            return "Dragged (\(fx), \(fy)) -> (\(tx), \(ty))"

        case let .typeText(text, pressEnter):
            try ensureAccessibility()
            try await performTypeText(text, pressEnter: pressEnter)
            return pressEnter ? "Typed \(text.count) chars + Return" : "Typed \(text.count) chars"

        case let .hotkey(keys):
            try ensureAccessibility()
            try performHotkey(keys)
            return "Pressed \(keys.joined(separator: "+"))"

        case let .scroll(x, y, dx, dy):
            try ensureAccessibility()
            let pt = CoordinateMapper.normalizedToDisplayPoint(
                x: Double(x), y: Double(y), displayBounds: displayBounds
            )
            postMouse(type: .mouseMoved, at: pt, button: .left)
            try await Task.sleep(nanoseconds: 5_000_000)
            try await performScroll(dx: dx, dy: dy)
            return "Scrolled (\(dx), \(dy)) at (\(x), \(y))"

        case let .openApp(name):
            try await openApplication(named: name)
            return "Opened \(name)"

        case let .openURL(raw):
            guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw ActuatorError.invalidURL(raw)
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            if !opened { throw ActuatorError.invalidURL(raw) }
            return "Opened \(url.absoluteString)"

        case let .runInTerminal(command):
            try runCommandInTerminal(command)
            return "Launched in Terminal: \(command)"

        case let .wait(ms):
            let clamped = UInt64(max(30, min(ms, 5000)))
            try await Task.sleep(nanoseconds: clamped * 1_000_000)
            return "Waited \(clamped) ms"

        case .annotate, .clearAnnotations, .zoom, .overview, .speak, .askUser, .done:
            return action.shortDescription
        }
    }

    private func ensureAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw ActuatorError.accessibilityDenied
        }
    }

    private func postMouse(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int64 = 1
    ) {
        guard let ev = CGEvent(
            mouseEventSource: sharedSource,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.post(tap: .cghidEventTap)
    }

    private func performClick(at point: CGPoint, rightButton: Bool, clickCount: Int) async throws {
        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = rightButton ? .right : .left

        postMouse(type: .mouseMoved, at: point, button: btn)
        try await Task.sleep(nanoseconds: 5_000_000)

        for idx in 1...max(1, clickCount) {
            postMouse(type: downType, at: point, button: btn, clickState: Int64(idx))
            try await Task.sleep(nanoseconds: 9_000_000)
            postMouse(type: upType, at: point, button: btn, clickState: Int64(idx))
            if idx < clickCount {
                try await Task.sleep(nanoseconds: 18_000_000)
            }
        }
    }

    private func performDrag(from start: CGPoint, to end: CGPoint) async throws {
        postMouse(type: .mouseMoved, at: start, button: .left)
        try await Task.sleep(nanoseconds: 6_000_000)
        postMouse(type: .leftMouseDown, at: start, button: .left)
        let steps = 8
        for i in 1...steps {
            let linear = Double(i) / Double(steps)
            // Cosine ease-in-out curve for smooth window/slider tracking
            let t = 0.5 - 0.5 * cos(Double.pi * linear)
            let p = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            postMouse(type: .leftMouseDragged, at: p, button: .left)
            try await Task.sleep(nanoseconds: 7_000_000)
        }
        postMouse(type: .leftMouseUp, at: end, button: .left)
    }

    /// Interprets small magnitudes (`|delta| <= 20`) as scroll lines and larger magnitudes
    /// (e.g. `-300`, `-500` emitted by vision models thinking in pixels) as clamped pixel deltas
    /// split into 4 smooth micro-ticks so browsers never jump past the entire page in one frame.
    private func performScroll(dx: Int, dy: Int) async throws {
        let usePixels = abs(dx) > 20 || abs(dy) > 20
        if !usePixels {
            postScroll(dx: Int32(dx), dy: Int32(dy), units: .line)
            return
        }
        let clampedX = max(-600, min(600, dx))
        let clampedY = max(-600, min(600, dy))
        let ticks = 4
        for i in 0..<ticks {
            let stepX = clampedX / ticks + (i == ticks - 1 ? clampedX % ticks : 0)
            let stepY = clampedY / ticks + (i == ticks - 1 ? clampedY % ticks : 0)
            postScroll(dx: Int32(stepX), dy: Int32(stepY), units: .pixel)
            if i < ticks - 1 {
                try await Task.sleep(nanoseconds: 6_000_000)
            }
        }
    }

    private func postScroll(dx: Int32, dy: Int32, units: CGScrollEventUnit = .line) {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: sharedSource,
            units: units,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    /// Chunks up to 16 UTF-16 code units per `CGEventKeyboardSetUnicodeString` (~30× faster than
    /// char-by-char while remaining 100% layout-independent and Unicode-safe).
    private func performTypeText(_ text: String, pressEnter: Bool) async throws {
        var chunk: [UniChar] = []
        chunk.reserveCapacity(16)

        func flushChunk() async throws {
            guard !chunk.isEmpty else { return }
            var buf = chunk
            chunk.removeAll(keepingCapacity: true)
            guard let down = CGEvent(keyboardEventSource: sharedSource, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: sharedSource, virtualKey: 0, keyDown: false) else {
                throw ActuatorError.eventCreationFailed
            }
            down.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
            down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: &buf)
            up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: &buf)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            try await Task.sleep(nanoseconds: 2_500_000)
        }

        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                try await flushChunk()
                try postKey(code: CGKeyCode(kVK_Return), flags: [])
                try await Task.sleep(nanoseconds: 4_000_000)
            } else if scalar == "\t" {
                try await flushChunk()
                try postKey(code: CGKeyCode(kVK_Tab), flags: [])
                try await Task.sleep(nanoseconds: 4_000_000)
            } else {
                let u16 = Array(String(scalar).utf16)
                if chunk.count + u16.count > 16 {
                    try await flushChunk()
                }
                chunk.append(contentsOf: u16)
            }
        }
        try await flushChunk()

        if pressEnter {
            try await Task.sleep(nanoseconds: 8_000_000)
            try postKey(code: CGKeyCode(kVK_Return), flags: [])
        }
    }

    private func performHotkey(_ keys: [String]) throws {
        var flags: CGEventFlags = []
        var primaryCode: CGKeyCode?
        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default:
                if let code = Self.keyCode(for: k) {
                    primaryCode = code
                }
            }
        }
        guard let code = primaryCode else {
            throw ActuatorError.eventCreationFailed
        }
        try postKey(code: code, flags: flags)
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags) throws {
        guard let down = CGEvent(keyboardEventSource: sharedSource, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: sharedSource, virtualKey: code, keyDown: false) else {
            throw ActuatorError.eventCreationFailed
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func openApplication(named name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ActuatorError.appNotFound(name) }
        let key = trimmed.lowercased()

        // Fast path (<1 ms): if already running, activate directly without launching `/usr/bin/open`.
        let activatedRunning = await MainActor.run { () -> Bool in
            for app in NSWorkspace.shared.runningApplications {
                if let loc = app.localizedName?.lowercased(), loc == key {
                    return app.activate(options: [])
                }
            }
            return false
        }
        if activatedRunning { return }

        if let cached = appURLCache.withLock({ $0[key] }) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: cached, configuration: cfg)
            return
        }

        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        let aliases: [String: String] = [
            "chrome": "Google Chrome",
            "vs code": "Visual Studio Code",
            "vscode": "Visual Studio Code",
            "settings": "System Settings",
            "iterm": "iTerm",
            "iterm2": "iTerm",
        ]
        let resolvedName = aliases[key] ?? trimmed
        let resolvedKey = resolvedName.lowercased()
        var appURL: URL?
        let fileName = resolvedName.hasSuffix(".app") ? resolvedName : "\(resolvedName).app"
        for dir in searchDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                appURL = candidate
                break
            }
        }
        // Case-insensitive exact bundle match across standard macOS application directories
        if appURL == nil {
            let fm = FileManager.default
            for dir in searchDirs {
                guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                if let match = items.first(where: {
                    $0.lowercased() == "\(resolvedKey).app" || $0.lowercased() == resolvedKey
                }) {
                    appURL = URL(fileURLWithPath: dir).appendingPathComponent(match)
                    break
                }
            }
        }

        if let appURL {
            appURLCache.withLock { $0[key] = appURL }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", resolvedName]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw ActuatorError.appNotFound(trimmed)
        }
    }

    private func runCommandInTerminal(_ command: String) throws {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw ActuatorError.appNotFound("Terminal")
        }
    }

    public static func keyCode(for key: String) -> CGKeyCode? {
        keyCodeTable[key.lowercased()]
    }
}
