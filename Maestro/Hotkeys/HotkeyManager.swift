import AppKit
import Carbon.HIToolbox

/// Global hotkeys via Carbon HotKey API. Three signers:
///   ⌥⌘Space → onToggle (panel show/hide)
///   ⌥⌘.     → onReplay (next canned whisper)
///   ⌥⌘K     → onSettings
@MainActor
final class HotkeyManager {
    var onToggle: () -> Void = {}
    var onReplay: () -> Void = {}
    var onSettings: () -> Void = {}
    var onLookNow: () -> Void = {}
    /// "Expert mode" — user explicitly asks for an opinionated tip from the
    /// right master, biased by their persona. Bound to ⌃⌘Z.
    var onExpertTip: () -> Void = {}

    private var refs: [EventHotKeyRef?] = []

    func install() {
        installHandler()
        register(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | optionKey))
        register(id: 2, keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(cmdKey | optionKey))
        register(id: 3, keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))
        register(id: 4, keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(cmdKey | optionKey))
        // ⌃⌘Z — expert tip. Avoids ⌘Z (Undo) and ⇧⌘Z (Redo) collisions.
        register(id: 5, keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(cmdKey | controlKey))
    }

    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        var hkID = EventHotKeyID(signature: OSType(0x4D4145), id: id) // 'MAE'
        let status = RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr {
            refs.append(ref)
        } else {
            Logger.error("Hotkey \(id) registration failed (\(status))")
        }
    }

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, eventRef, userData in
            guard let eventRef, let userData else { return noErr }
            var hk = EventHotKeyID()
            GetEventParameter(eventRef, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                switch hk.id {
                case 1: mgr.onToggle()
                case 2: mgr.onReplay()
                case 3: mgr.onSettings()
                case 4: mgr.onLookNow()
                case 5: mgr.onExpertTip()
                default: break
                }
            }
            return noErr
        }, 1, &spec, unmanaged, nil)
    }
}
