import Foundation
import AppKit
import CoreGraphics

/// Maps macOS hardware virtual key codes (CGKeyCode / NSEvent.keyCode) to mac-server's
/// InputController string key identifiers.
enum KeyMapper {
    static let keyCodeToName: [UInt16: String] = [
        // Letters
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
        11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
        31: "o", 32: "u", 34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m",

        // Numbers & Symbols
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 33: "[",
        39: "'", 41: ";", 42: "\\", 43: ",", 44: "/", 47: ".", 50: "`",

        // Core Control Keys
        36: "enter",
        48: "tab",
        49: "space",
        51: "backspace",
        53: "escape",
        57: "capslock",

        // Function Keys
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
        98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        105: "f13", 107: "f14", 113: "f15", 106: "f16", 64: "f17", 79: "f18", 80: "f19", 90: "f20",

        // Navigation & Editing
        114: "insert",
        115: "home",
        116: "pageup",
        117: "forwarddelete",
        119: "end",
        121: "pagedown",
        123: "left",
        124: "right",
        125: "down",
        126: "up",

        // Numpad
        71: "numlock",
        82: "numpad0", 83: "numpad1", 84: "numpad2", 85: "numpad3", 86: "numpad4",
        87: "numpad5", 88: "numpad6", 89: "numpad7", 91: "numpad8", 92: "numpad9",
        65: "numpad_dot", 67: "numpad_multiply", 69: "numpad_add",
        75: "numpad_divide", 76: "numpad_enter", 78: "numpad_subtract", 81: "numpad_equals"
    ]

    static let modifierKeyCodeToName: [UInt16: String] = [
        55: "cmd",      // Left Command
        54: "cmd",      // Right Command
        56: "shift",    // Left Shift
        60: "shift",    // Right Shift
        58: "opt",      // Left Option
        61: "opt",      // Right Option
        59: "ctrl",     // Left Control
        62: "ctrl",     // Right Control
        63: "fn"        // Globe / Fn
    ]

    static func keyName(for keyCode: UInt16) -> String? {
        keyCodeToName[keyCode]
    }

    static func modifierName(for keyCode: UInt16) -> String? {
        modifierKeyCodeToName[keyCode]
    }

    static func modifiers(from flags: NSEvent.ModifierFlags) -> [String] {
        var result: [String] = []
        if flags.contains(.command) { result.append("cmd") }
        if flags.contains(.shift) { result.append("shift") }
        if flags.contains(.option) { result.append("opt") }
        if flags.contains(.control) { result.append("ctrl") }
        if flags.contains(.function) { result.append("fn") }
        return result
    }

    static func modifiers(from cgFlags: CGEventFlags) -> [String] {
        var result: [String] = []
        if cgFlags.contains(.maskCommand) { result.append("cmd") }
        if cgFlags.contains(.maskShift) { result.append("shift") }
        if cgFlags.contains(.maskAlternate) { result.append("opt") }
        if cgFlags.contains(.maskControl) { result.append("ctrl") }
        if cgFlags.contains(.maskSecondaryFn) { result.append("fn") }
        return result
    }

    static func isModifierDown(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        switch keyCode {
        case 54, 55: return flags.contains(.command)
        case 56, 60: return flags.contains(.shift)
        case 58, 61: return flags.contains(.option)
        case 59, 62: return flags.contains(.control)
        case 63: return flags.contains(.function)
        default: return false
        }
    }

    static func isModifierDown(keyCode: UInt16, cgFlags: CGEventFlags) -> Bool {
        switch keyCode {
        case 54, 55: return cgFlags.contains(.maskCommand)
        case 56, 60: return cgFlags.contains(.maskShift)
        case 58, 61: return cgFlags.contains(.maskAlternate)
        case 59, 62: return cgFlags.contains(.maskControl)
        case 63: return cgFlags.contains(.maskSecondaryFn)
        default: return false
        }
    }
}
