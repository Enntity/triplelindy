// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import CoreGraphics
import Foundation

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
            return "Accessibility permission is required to click and type. Enable TripleLindy in System Settings > Privacy & Security > Accessibility."
        case let .invalidURL(u):
            return "Invalid URL: \(u)"
        case let .appNotFound(name):
            return "Could not launch macOS application: \(name)"
        case .eventCreationFailed:
            return "Failed to create macOS CGEvent."
        }
    }
}

/// Native macOS `CGEvent` + `NSWorkspace` desktop actuator with synthetic event tagging.
public final class MacActuator: DesktopActuator, @unchecked Sendable {
    public init() {}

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
            try await Task.sleep(nanoseconds: 20_000_000)
            postScroll(dx: Int32(dx), dy: Int32(dy))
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

        case let .wait(ms):
            let clamped = UInt64(max(50, min(ms, 5000)))
            try await Task.sleep(nanoseconds: clamped * 1_000_000)
            return "Waited \(clamped) ms"

        case .annotate, .clearAnnotations, .speak, .askUser, .done:
            return action.shortDescription
        }
    }

    private func ensureAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw ActuatorError.accessibilityDenied
        }
    }

    private func makeSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = TripleLindySyntheticEventTag
        return src
    }

    private func postMouse(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int64 = 1
    ) {
        guard let ev = CGEvent(
            mouseEventSource: makeSource(),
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
        try await Task.sleep(nanoseconds: 18_000_000)

        for idx in 1...max(1, clickCount) {
            postMouse(type: downType, at: point, button: btn, clickState: Int64(idx))
            try await Task.sleep(nanoseconds: 22_000_000)
            postMouse(type: upType, at: point, button: btn, clickState: Int64(idx))
            if idx < clickCount {
                try await Task.sleep(nanoseconds: 35_000_000)
            }
        }
    }

    private func performDrag(from start: CGPoint, to end: CGPoint) async throws {
        postMouse(type: .mouseMoved, at: start, button: .left)
        try await Task.sleep(nanoseconds: 20_000_000)
        postMouse(type: .leftMouseDown, at: start, button: .left)
        let steps = 12
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let p = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            postMouse(type: .leftMouseDragged, at: p, button: .left)
            try await Task.sleep(nanoseconds: 14_000_000)
        }
        postMouse(type: .leftMouseUp, at: end, button: .left)
    }

    private func postScroll(dx: Int32, dy: Int32) {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: makeSource(),
            units: .line,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    private func performTypeText(_ text: String, pressEnter: Bool) async throws {
        let src = makeSource()
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                try postKey(code: CGKeyCode(kVK_Return), flags: [], source: src)
            } else if scalar == "\t" {
                try postKey(code: CGKeyCode(kVK_Tab), flags: [], source: src)
            } else {
                var utf16 = Array(String(scalar).utf16)
                guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                    throw ActuatorError.eventCreationFailed
                }
                down.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: TripleLindySyntheticEventTag)
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            try await Task.sleep(nanoseconds: 6_000_000)
        }
        if pressEnter {
            try await Task.sleep(nanoseconds: 16_000_000)
            try postKey(code: CGKeyCode(kVK_Return), flags: [], source: src)
        }
    }

    private func performHotkey(_ keys: [String]) throws {
        var flags: CGEventFlags = []
        var primaryCode: CGKeyCode?
        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                if let code = Self.keyCode(for: k) {
                    primaryCode = code
                }
            }
        }
        guard let code = primaryCode else {
            throw ActuatorError.eventCreationFailed
        }
        try postKey(code: code, flags: flags, source: makeSource())
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags, source: CGEventSource?) throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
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

        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        var appURL: URL?
        let fileName = trimmed.hasSuffix(".app") ? trimmed : "\(trimmed).app"
        for dir in searchDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                appURL = candidate
                break
            }
        }

        if let appURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
            return
        }

        // Fallback to `/usr/bin/open -a <name>` for Spotlight-indexed or renamed apps.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", trimmed]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw ActuatorError.appNotFound(trimmed)
        }
    }

    /// Maps normalized key names to macOS Carbon virtual key codes.
    public static func keyCode(for key: String) -> CGKeyCode? {
        switch key.lowercased() {
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "return", "enter": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space", " ": return CGKeyCode(kVK_Space)
        case "backspace", "delete": return CGKeyCode(kVK_Delete)
        case "forwarddelete": return CGKeyCode(kVK_ForwardDelete)
        case "esc", "escape": return CGKeyCode(kVK_Escape)
        case "up": return CGKeyCode(kVK_UpArrow)
        case "down": return CGKeyCode(kVK_DownArrow)
        case "left": return CGKeyCode(kVK_LeftArrow)
        case "right": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "minus", "-": return CGKeyCode(kVK_ANSI_Minus)
        case "equal", "=": return CGKeyCode(kVK_ANSI_Equal)
        case "leftbracket", "[": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "rightbracket", "]": return CGKeyCode(kVK_ANSI_RightBracket)
        case "semicolon", ";": return CGKeyCode(kVK_ANSI_Semicolon)
        case "quote", "'": return CGKeyCode(kVK_ANSI_Quote)
        case "comma", ",": return CGKeyCode(kVK_ANSI_Comma)
        case "period", ".": return CGKeyCode(kVK_ANSI_Period)
        case "slash", "/": return CGKeyCode(kVK_ANSI_Slash)
        case "backslash", "\\": return CGKeyCode(kVK_ANSI_Backslash)
        case "grave", "`": return CGKeyCode(kVK_ANSI_Grave)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        default: return nil
        }
    }
}
