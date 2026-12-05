import Carbon
import Foundation

/// System-wide shortcuts via Carbon hot keys. Each `Slot` holds one shortcut and reports both its press and its
/// release, so the brush can treat its pen key as "held down".
final class GlobalHotkeyManager {
    enum Slot: UInt32 {
        /// Look up the word under the cursor
        case lookup = 1
        /// The brush's pen key (the key part of the brush shortcut)
        case brushPen = 2
        /// Return / keypad Enter / Esc, taken only while a brush session is open
        case sessionSave = 3
        case sessionSaveKeypad = 4
        case sessionCancel = 5
    }

    private struct Registration {
        var ref: EventHotKeyRef?
        let onPress: () -> Void
        let onRelease: () -> Void
    }

    private static let signature = OSType(0x4C4B5550) // "LKUP"
    private var registrations: [UInt32: Registration] = [:]
    private var eventHandlerRef: EventHandlerRef?

    init() {
        installEventHandler()
    }

    deinit {
        for slot in registrations.keys {
            if let ref = registrations[slot]?.ref { UnregisterEventHotKey(ref) }
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Replaces whatever `slot` held. Returns false if macOS refused the shortcut (e.g. another app owns it).
    @discardableResult
    func register(
        _ slot: Slot,
        config: HotkeyConfig,
        onPress: @escaping () -> Void,
        onRelease: @escaping () -> Void = {}
    ) -> Bool {
        unregister(slot)

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            config.keyCode,
            config.modifiers,
            EventHotKeyID(signature: Self.signature, id: slot.rawValue),
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        guard status == noErr else {
            NSLog("Muninn: Failed to register hotkey %@ (OSStatus %d)", config.displayTitle, status)
            return false
        }
        registrations[slot.rawValue] = Registration(ref: ref, onPress: onPress, onRelease: onRelease)
        return true
    }

    func unregister(_ slot: Slot) {
        if let ref = registrations[slot.rawValue]?.ref {
            UnregisterEventHotKey(ref)
        }
        registrations[slot.rawValue] = nil
    }

    private func handle(id: UInt32, isRelease: Bool) {
        guard let registration = registrations[id] else { return }
        if isRelease {
            registration.onRelease()
        } else {
            registration.onPress()
        }
    }

    private func installEventHandler() {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            let isRelease = GetEventKind(event) == UInt32(kEventHotKeyReleased)
            let id = hotKeyID.id
            DispatchQueue.main.async {
                manager.handle(id: id, isRelease: isRelease)
            }
            return noErr
        }

        InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            eventTypes.count,
            &eventTypes,
            selfPtr,
            &eventHandlerRef
        )
    }
}
