import UIKit

/// Maps iOS hardware keyboard HID usages (`UIKey.keyCode`) to mac-server InputController key names.
/// Hardware keys are passed through as `key_event` down/up so the Mac's own input method handles them.
enum HIDKeyMapper {
    static func modifierName(for usage: UIKeyboardHIDUsage) -> String? {
        switch usage {
        case .keyboardLeftGUI, .keyboardRightGUI: return "cmd"
        case .keyboardLeftShift, .keyboardRightShift: return "shift"
        case .keyboardLeftAlt, .keyboardRightAlt: return "opt"
        case .keyboardLeftControl, .keyboardRightControl: return "ctrl"
        default: return nil
        }
    }

    static func keyName(for usage: UIKeyboardHIDUsage) -> String? {
        if let name = table[usage.rawValue] { return name }
        return nil
    }

    private static let table: [Int: String] = {
        var map: [Int: String] = [:]
        // Letters a-z: HID 0x04...0x1D
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        for (i, ch) in letters.enumerated() {
            map[UIKeyboardHIDUsage.keyboardA.rawValue + i] = String(ch)
        }
        // Digits 1-9, 0: HID 0x1E...0x27
        let digits = Array("1234567890")
        for (i, ch) in digits.enumerated() {
            map[UIKeyboardHIDUsage.keyboard1.rawValue + i] = String(ch)
        }
        // F1-F12: HID 0x3A...0x45, F13-F20: HID 0x68...0x6F
        for i in 0..<12 {
            map[UIKeyboardHIDUsage.keyboardF1.rawValue + i] = "f\(i + 1)"
        }
        for i in 0..<8 {
            map[UIKeyboardHIDUsage.keyboardF13.rawValue + i] = "f\(i + 13)"
        }

        let named: [(UIKeyboardHIDUsage, String)] = [
            (.keyboardReturnOrEnter, "enter"),
            (.keyboardEscape, "escape"),
            (.keyboardDeleteOrBackspace, "backspace"),
            (.keyboardTab, "tab"),
            (.keyboardSpacebar, "space"),
            (.keyboardHyphen, "-"),
            (.keyboardEqualSign, "="),
            (.keyboardOpenBracket, "["),
            (.keyboardCloseBracket, "]"),
            (.keyboardBackslash, "\\"),
            (.keyboardNonUSPound, "\\"),
            (.keyboardSemicolon, ";"),
            (.keyboardQuote, "'"),
            (.keyboardGraveAccentAndTilde, "`"),
            (.keyboardComma, ","),
            (.keyboardPeriod, "."),
            (.keyboardSlash, "/"),
            (.keyboardCapsLock, "capslock"),
            (.keyboardInsert, "insert"),
            (.keyboardHome, "home"),
            (.keyboardPageUp, "pageup"),
            (.keyboardDeleteForward, "forwarddelete"),
            (.keyboardEnd, "end"),
            (.keyboardPageDown, "pagedown"),
            (.keyboardRightArrow, "right"),
            (.keyboardLeftArrow, "left"),
            (.keyboardDownArrow, "down"),
            (.keyboardUpArrow, "up"),
            (.keypadNumLock, "numlock"),
            (.keypadSlash, "numpad_divide"),
            (.keypadAsterisk, "numpad_multiply"),
            (.keypadHyphen, "numpad_subtract"),
            (.keypadPlus, "numpad_add"),
            (.keypadEnter, "numpad_enter"),
            (.keypad1, "numpad1"), (.keypad2, "numpad2"), (.keypad3, "numpad3"),
            (.keypad4, "numpad4"), (.keypad5, "numpad5"), (.keypad6, "numpad6"),
            (.keypad7, "numpad7"), (.keypad8, "numpad8"), (.keypad9, "numpad9"),
            (.keypad0, "numpad0"),
            (.keypadPeriod, "numpad_dot"),
            (.keypadEqualSign, "numpad_equals")
        ]
        for (usage, name) in named {
            map[usage.rawValue] = name
        }
        return map
    }()

    /// Maps a single typed character (software keyboard) to a server key name, used when a sticky
    /// modifier is armed so "⌘ + c" becomes a real shortcut instead of literal text.
    static func keyName(forCharacter ch: Character) -> String? {
        let lower = String(ch).lowercased()
        if lower == " " { return "space" }
        if lower == "\n" || lower == "\r" { return "enter" }
        if lower == "\t" { return "tab" }
        let allowed = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`"
        if lower.count == 1, allowed.contains(lower) { return lower }
        return nil
    }
}
