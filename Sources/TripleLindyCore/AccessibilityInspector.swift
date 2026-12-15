// SPDX-License-Identifier: Apache-2.0
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Reads frontmost app metadata and interactive macOS Accessibility element centers.
public protocol DesktopContextProvider: Sendable {
    func inspect(displayBounds: CGRect) async -> DesktopContext
}

/// Native macOS Accessibility (`AXUIElement`) inspector that fuses structured UI element centers
/// (mapped onto Qwen4's 0–1000 coordinate grid) with screenshots for pinpoint click accuracy.
public final class MacAccessibilityInspector: DesktopContextProvider, @unchecked Sendable {
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
        "AXMenuButton", "AXMenuItem", "AXLink", "AXTab", "AXSlider",
        "AXSwitch", "AXToolbarButton", "AXIncrementor",
    ]

    public init() {}

    public func inspect(displayBounds: CGRect) async -> DesktopContext {
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName ?? ""
        guard let pid = front?.processIdentifier else {
            return DesktopContext(frontmostApp: appName, displayBounds: displayBounds)
        }
        guard AXIsProcessTrusted() else {
            return DesktopContext(frontmostApp: appName, displayBounds: displayBounds)
        }

        let appElem = AXUIElementCreateApplication(pid)
        var focusedWinObj: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(
            appElem,
            kAXFocusedWindowAttribute as CFString,
            &focusedWinObj
        )
        let rootWindow: AXUIElement
        var windowTitle = ""
        if winErr == .success, let focusedWinObj, CFGetTypeID(focusedWinObj) == AXUIElementGetTypeID() {
            rootWindow = (focusedWinObj as! AXUIElement)
            windowTitle = axString(rootWindow, kAXTitleAttribute as CFString) ?? ""
        } else {
            rootWindow = appElem
        }

        let elements = collectInteractiveElements(
            root: rootWindow,
            displayBounds: displayBounds,
            maxDepth: 5,
            maxVisited: 220,
            maxResults: 30
        )

        return DesktopContext(
            frontmostApp: appName,
            windowTitle: windowTitle,
            displayBounds: displayBounds,
            elements: elements
        )
    }

    private func collectInteractiveElements(
        root: AXUIElement,
        displayBounds: CGRect,
        maxDepth: Int,
        maxVisited: Int,
        maxResults: Int
    ) -> [UIElementHint] {
        var results: [UIElementHint] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        var seenKeys: Set<String> = []

        while head < queue.count && visited < maxVisited && results.count < maxResults {
            let (elem, depth) = queue[head]
            head += 1
            visited += 1

            let role = axString(elem, kAXRoleAttribute as CFString) ?? ""
            if Self.interactiveRoles.contains(role), let frame = axFrame(elem) {
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if frame.width >= 4, frame.height >= 4, displayBounds.contains(center) {
                    let title = bestLabel(for: elem)
                    if !title.isEmpty {
                        let norm = CoordinateMapper.displayPointToNormalized(
                            point: center,
                            displayBounds: displayBounds
                        )
                        let dedupKey = "\(role)|\(title)|\(norm.x / 10)|\(norm.y / 10)"
                        if !seenKeys.contains(dedupKey) {
                            seenKeys.insert(dedupKey)
                            let val = axSafeValuePreview(elem, role: role)
                            let shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                            results.append(
                                UIElementHint(
                                    role: shortRole,
                                    title: String(title.prefix(64)),
                                    valuePreview: val,
                                    normX: norm.x,
                                    normY: norm.y
                                )
                            )
                        }
                    }
                }
            }

            guard depth < maxDepth else { continue }
            for child in axChildren(elem).prefix(40) {
                queue.append((child, depth + 1))
            }
        }
        return results
    }

    private func bestLabel(for elem: AXUIElement) -> String {
        for attr in [
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            kAXHelpAttribute as CFString,
        ] {
            if let s = axString(elem, attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                return s
            }
        }
        return ""
    }

    private func axSafeValuePreview(_ elem: AXUIElement, role: String) -> String {
        // Never leak contents of secure/password fields into prompts!
        let subrole = axString(elem, kAXSubroleAttribute as CFString) ?? ""
        if subrole == "AXSecureTextField" {
            return "[password]"
        }
        guard role == "AXTextField" || role == "AXSearchField" || role == "AXCheckBox" || role == "AXSwitch" else {
            return ""
        }
        if let s = axString(elem, kAXValueAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !s.isEmpty {
            return String(s.prefix(40))
        }
        return ""
    }

    private func axString(_ elem: AXUIElement, _ attr: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr, &value) == .success, let value else {
            return nil
        }
        return value as? String
    }

    private func axChildren(_ elem: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &value) == .success,
              let arr = value as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private func axFrame(_ elem: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue((posRef as! AXValue), .cgPoint, &pt),
              AXValueGetValue((sizeRef as! AXValue), .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
