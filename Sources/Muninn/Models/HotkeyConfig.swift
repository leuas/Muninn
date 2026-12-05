import AppKit
import Carbon
import Foundation

struct HotkeyConfig: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var displayTitle: String

    static let commandD = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_D),
        modifiers: UInt32(cmdKey),
        displayTitle: "⌘D"
    )

    static let optionQ = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_Q),
        modifiers: UInt32(optionKey),
        displayTitle: "⌥Q"
    )

    static let commandShiftD = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_D),
        modifiers: UInt32(cmdKey | shiftKey),
        displayTitle: "⌘⇧D"
    )

    static let optionD = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_D),
        modifiers: UInt32(optionKey),
        displayTitle: "⌥D"
    )

    static let controlOptionD = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_D),
        modifiers: UInt32(controlKey | optionKey),
        displayTitle: "⌃⌥D"
    )

    static let presets: [HotkeyConfig] = [
        .commandD,
        .optionQ,
        .commandShiftD,
        .optionD,
        .controlOptionD
    ]

    /// Brush: hold ⌃⌥ to stay in brush mode, hold D to paint.
    static let brushDefault = controlOptionD
    /// Used instead when the lookup shortcut is already ⌃⌥D.
    static let brushFallback = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_B),
        modifiers: UInt32(controlKey | optionKey),
        displayTitle: "⌃⌥B"
    )

    /// Keys a brush session takes over while it is open
    static let sessionReturn = HotkeyConfig(keyCode: UInt32(kVK_Return), modifiers: 0, displayTitle: "↩")
    static let sessionKeypadEnter = HotkeyConfig(keyCode: UInt32(kVK_ANSI_KeypadEnter), modifiers: 0, displayTitle: "⌤")
    static let sessionEscape = HotkeyConfig(keyCode: UInt32(kVK_Escape), modifiers: 0, displayTitle: "Esc")

    /// Same keys, ignoring the display title.
    func hasSameKeys(as other: HotkeyConfig) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }

    /// The modifier part alone, e.g. "⌃⌥".
    var modifierSymbols: String {
        Self.modifierString(modifiers)
    }

    /// The key part alone, e.g. "D".
    var keySymbol: String {
        Self.keyCodeToString(keyCode)
    }

    /// Whether every modifier this shortcut needs is still held in `flags`.
    func modifiersHeld(in flags: NSEvent.ModifierFlags) -> Bool {
        let required: [(carbon: Int, flag: NSEvent.ModifierFlags)] = [
            (cmdKey, .command), (optionKey, .option), (controlKey, .control), (shiftKey, .shift)
        ]
        return required.allSatisfy { mod in
            (modifiers & UInt32(mod.carbon)) == 0 || flags.contains(mod.flag)
        }
    }

    static func symbolString(keyCode: UInt32, modifiers: UInt32) -> String {
        modifierString(modifiers) + keyCodeToString(keyCode)
    }

    static func modifierString(_ modifiers: UInt32) -> String {
        var parts = ""
        if (modifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        return parts
    }

    static func keyCodeToString(_ keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_Space: return "Space"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        default: return "Key(\(keyCode))"
        }
    }
}
