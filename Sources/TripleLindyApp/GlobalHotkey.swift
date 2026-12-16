// SPDX-License-Identifier: Apache-2.0
import Carbon
import Foundation

/// Registers global macOS hotkeys (`Command + Shift + L` for Lindy, plus `Control + Option + Space`)
/// to summon TripleLindy from anywhere without colliding with Spotlight (`⌘Space`), Grok (`⌥Space`),
/// or macOS Input Sources (`⌃Space`).
final class GlobalHotkeyManager {
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var callback: (() -> Void)?
    public private(set) var activeShortcutLabel: String = "⌘⇧L"

    func registerControlSpace(onTrigger: @escaping () -> Void) {
        unregister()
        self.callback = onTrigger

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.callback?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        let candidates: [(id: UInt32, keyCode: UInt32, mods: UInt32, label: String)] = [
            (1, UInt32(kVK_ANSI_L), UInt32(cmdKey | shiftKey), "⌘⇧L"),
            (2, UInt32(kVK_Space), UInt32(controlKey | optionKey), "⌃⌥Space"),
        ]
        var registeredLabels: [String] = []
        for c in candidates {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: OSType(0x544C_4E44), id: c.id) // 'TLND'
            let st = RegisterEventHotKey(
                c.keyCode,
                c.mods,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if st == noErr, let ref {
                hotKeyRefs.append(ref)
                registeredLabels.append(c.label)
            }
        }
        if !registeredLabels.isEmpty {
            activeShortcutLabel = registeredLabels.joined(separator: " / ")
        }
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        callback = nil
    }

    deinit {
        unregister()
    }
}
