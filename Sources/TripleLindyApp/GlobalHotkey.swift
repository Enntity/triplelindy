// SPDX-License-Identifier: Apache-2.0
import Carbon
import Foundation

/// Registers global macOS hotkeys:
/// - `⌘⇧L` (Command + Shift + L): focus the command pill for typing (or stop an active run)
/// - `⌘⇧M` (Command + Shift + M) & `⌃⌥Space`: toggle live voice listening from anywhere
final class GlobalHotkeyManager {
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var onFocusCallback: (() -> Void)?
    private var onVoiceCallback: (() -> Void)?

    func register(
        onFocus: @escaping () -> Void,
        onToggleVoice: @escaping () -> Void
    ) {
        unregister()
        self.onFocusCallback = onFocus
        self.onVoiceCallback = onToggleVoice

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return noErr }
                let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let isVoice = (hkID.id == 2 || hkID.id == 3)
                DispatchQueue.main.async {
                    if isVoice {
                        mgr.onVoiceCallback?()
                    } else {
                        mgr.onFocusCallback?()
                    }
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        let bindings: [(id: UInt32, keyCode: UInt32, mods: UInt32)] = [
            (1, UInt32(kVK_ANSI_L), UInt32(cmdKey | shiftKey)),           // ⌘⇧L -> Focus pill / stop
            (2, UInt32(kVK_ANSI_M), UInt32(cmdKey | shiftKey)),           // ⌘⇧M -> Toggle live voice
            (3, UInt32(kVK_Space), UInt32(controlKey | optionKey)),       // ⌃⌥Space -> Toggle live voice
        ]
        for b in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: OSType(0x544C_4E44), id: b.id) // 'TLND'
            let st = RegisterEventHotKey(
                b.keyCode,
                b.mods,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if st == noErr, let ref {
                hotKeyRefs.append(ref)
            }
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
        onFocusCallback = nil
        onVoiceCallback = nil
    }

    deinit {
        unregister()
    }
}
