// SPDX-License-Identifier: Apache-2.0
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// Reads frontmost app metadata and interactive macOS Accessibility element centers.
public protocol DesktopContextProvider: Sendable {
    func inspect(displayBounds: CGRect) async -> DesktopContext
}

/// Micro-optimized macOS Accessibility inspector:
/// - Batches 8 AX attributes per node via `AXUIElementCopyMultipleAttributeValues` (1 Mach IPC vs 8)
/// - Enforces a strict 50 ms Mach IPC timeout (`AXUIElementSetMessagingTimeout`) so hung apps never stall
/// - Caps total BFS traversal to a hard 20 ms wall-clock budget so heavy Electron/Chrome DOMs stay snappy
/// - Masks `AXSecureTextField` values so passwords never leave the Mac.
public final class MacAccessibilityInspector: DesktopContextProvider, @unchecked Sendable {
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
        "AXMenuButton", "AXMenuItem", "AXLink", "AXTab", "AXSlider",
        "AXSwitch", "AXToolbarButton", "AXIncrementor",
    ]

    private static let valueRoles: Set<String> = [
        "AXTextField", "AXSearchField", "AXCheckBox", "AXSwitch",
    ]

    /// Roles that never contain useful interactive children or can be skipped without extra IPCs.
    private static let leafSkipRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXSplitter", "AXScrollBar", "AXValueIndicator",
    ]

    private static let batchAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXPlaceholderValueAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXChildrenAttribute as CFString,
    ] as CFArray

    /// At `depth == maxDepth` omit `kAXChildrenAttribute` so target apps skip serializing child arrays.
    private static let leafBatchAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXPlaceholderValueAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
    ] as CFArray

    private static let chromiumAppHints: [String] = [
        "chrome", "brave", "arc", "edge", "chromium", "electron",
        "antigravity", "cursor", "code", "slack", "discord",
    ]

    private let wallBudgetMs: Double
    private let enhancedPIDs = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    public init(wallBudgetMs: Double = 20.0) {
        self.wallBudgetMs = max(5.0, wallBudgetMs)
    }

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
        AXUIElementSetMessagingTimeout(appElem, 0.05) // 50 ms hard IPC cap

        // Chromium / Electron apps lazily expose their AX tree only after AXEnhancedUserInterface=true.
        // Enable once per PID BEFORE walking so the very first step gets real interactive elements.
        let lowerApp = appName.lowercased()
        let isChromium = Self.chromiumAppHints.contains { lowerApp.contains($0) }
        var justEnabledEnhanced = false
        if isChromium {
            let needsEnable = enhancedPIDs.withLock { set -> Bool in
                if set.contains(pid) { return false }
                set.insert(pid)
                return true
            }
            if needsEnable {
                AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                justEnabledEnhanced = true
            }
        }

        var focusedWinObj: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(
            appElem,
            kAXFocusedWindowAttribute as CFString,
            &focusedWinObj
        )
        let rootWindow: AXUIElement
        var windowTitle = ""
        var activeURL = ""
        if winErr == .success, let focusedWinObj, CFGetTypeID(focusedWinObj) == AXUIElementGetTypeID() {
            rootWindow = (focusedWinObj as! AXUIElement)
            AXUIElementSetMessagingTimeout(rootWindow, 0.05)
            windowTitle = axString(rootWindow, kAXTitleAttribute as CFString) ?? ""
            if let doc = axString(rootWindow, kAXDocumentAttribute as CFString), !doc.isEmpty {
                activeURL = doc
            }
        } else {
            rootWindow = appElem
        }

        var elements = collectInteractiveElements(
            root: rootWindow,
            displayBounds: displayBounds,
            maxDepth: 9,
            maxVisited: 320,
            maxResults: 28
        )
        // One-time brief re-walk right after enabling AXEnhancedUserInterface if Chromium hadn't materialized yet.
        if elements.isEmpty && justEnabledEnhanced {
            try? await Task.sleep(nanoseconds: 18_000_000)
            elements = collectInteractiveElements(
                root: rootWindow,
                displayBounds: displayBounds,
                maxDepth: 9,
                maxVisited: 320,
                maxResults: 28
            )
        }

        return DesktopContext(
            frontmostApp: appName,
            windowTitle: windowTitle,
            activeURL: activeURL,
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
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(wallBudgetMs)))
        var results: [UIElementHint] = []
        results.reserveCapacity(maxResults)
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        queue.reserveCapacity(128)
        var head = 0
        var visited = 0
        var seenKeys: Set<String> = []

        while head < queue.count && visited < maxVisited && results.count < maxResults {
            if visited & 7 == 0 && ContinuousClock.now >= deadline {
                break
            }
            let (elem, depth) = queue[head]
            head += 1
            visited += 1

            let wantChildren = depth < maxDepth
            var valuesRef: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(
                elem,
                wantChildren ? Self.batchAttributes : Self.leafBatchAttributes,
                [],
                &valuesRef
            )
            let minExpected = wantChildren ? 8 : 7
            guard err == .success, let values = valuesRef as? [AnyObject], values.count >= minExpected else {
                continue
            }

            let role = (values[0] as? String) ?? ""
            if Self.leafSkipRoles.contains(role) {
                continue
            }

            if Self.interactiveRoles.contains(role),
               let frame = decodeAXRect(posObj: values[5], sizeObj: values[6]) {
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if frame.width >= 4, frame.height >= 4, displayBounds.contains(center) {
                    let title = firstNonEmpty(values[2], values[3], values[4])
                    if !title.isEmpty {
                        let norm = CoordinateMapper.displayPointToNormalized(
                            point: center,
                            displayBounds: displayBounds
                        )
                        let dedupKey = "\(role)|\(title)|\(norm.x / 10)|\(norm.y / 10)"
                        if seenKeys.insert(dedupKey).inserted {
                            let subrole = (values[1] as? String) ?? ""
                            let val = axSafeValuePreview(elem, role: role, subrole: subrole)
                            let shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                            results.append(
                                UIElementHint(
                                    role: shortRole,
                                    title: String(title.prefix(60)),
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
            if let children = values[7] as? [AXUIElement], !children.isEmpty {
                let limit = min(children.count, 36)
                for i in 0..<limit {
                    queue.append((children[i], depth + 1))
                }
            }
        }
        return results
    }

    private func firstNonEmpty(_ a: AnyObject, _ b: AnyObject, _ c: AnyObject) -> String {
        for obj in [a, b, c] {
            if let s = obj as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return ""
    }

    private func decodeAXRect(posObj: AnyObject, sizeObj: AnyObject) -> CGRect? {
        guard CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue((posObj as! AXValue), .cgPoint, &pt),
              AXValueGetValue((sizeObj as! AXValue), .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private func axSafeValuePreview(_ elem: AXUIElement, role: String, subrole: String) -> String {
        if subrole == "AXSecureTextField" {
            return "[password]"
        }
        guard Self.valueRoles.contains(role) else { return "" }
        if let s = axString(elem, kAXValueAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !s.isEmpty {
            return String(s.prefix(36))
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
}
