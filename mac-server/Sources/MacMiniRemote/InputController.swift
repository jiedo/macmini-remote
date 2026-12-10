import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

struct DisplayInfo: Identifiable, Hashable {
    let index: Int
    let id: CGDirectDisplayID
    let name: String
    let frame: CGRect

    var width: Int { Int(frame.width) }
    var height: Int { Int(frame.height) }
}

final class InputController {
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()

    static func isAccessibilityGranted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func listDisplays() -> [DisplayInfo] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let mainID = CGMainDisplayID()
            return [DisplayInfo(index: 0, id: mainID, name: "主屏", frame: CGDisplayBounds(mainID))]
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            let mainID = CGMainDisplayID()
            return [DisplayInfo(index: 0, id: mainID, name: "主屏", frame: CGDisplayBounds(mainID))]
        }
        let mainID = CGMainDisplayID()
        // Keep main display first, followed by remaining displays in spatial left-to-right order
        let sorted = displayIDs.sorted { a, b in
            if a == mainID { return true }
            if b == mainID { return false }
            return CGDisplayBounds(a).minX < CGDisplayBounds(b).minX
        }
        return sorted.enumerated().map { idx, did in
            let frame = CGDisplayBounds(did)
            let suffix = (did == mainID) ? " (主屏)" : ""
            return DisplayInfo(index: idx, id: did, name: "屏幕 \(idx + 1)\(suffix)", frame: frame)
        }
    }

    static func allDisplaysUnionBounds() -> CGRect {
        let displays = listDisplays()
        guard let first = displays.first else {
            return CGDisplayBounds(CGMainDisplayID())
        }
        return displays.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    func setActiveDisplay(id: CGDirectDisplayID) {
        activeDisplayID = id
    }

    func activeDisplayBounds() -> CGRect {
        CGDisplayBounds(activeDisplayID)
    }

    private func currentMouseLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func clampedToAllDisplays(_ point: CGPoint) -> CGPoint {
        let displays = Self.listDisplays()
        // If point already lies inside any display, keep it as-is
        if displays.contains(where: { $0.frame.contains(point) }) {
            return point
        }
        // Otherwise clamp to the nearest display frame
        let union = Self.allDisplaysUnionBounds()
        let x = min(max(point.x, union.minX), union.maxX - 1)
        let y = min(max(point.y, union.minY), union.maxY - 1)
        return CGPoint(x: x, y: y)
    }

    func moveMouseRelative(dx: Double, dy: Double) {
        let cur = currentMouseLocation()
        let next = clampedToAllDisplays(CGPoint(x: cur.x + dx, y: cur.y + dy))
        let eventType: CGEventType
        let button: CGMouseButton
        if leftButtonDown {
            eventType = .leftMouseDragged
            button = .left
        } else if rightButtonDown {
            eventType = .rightMouseDragged
            button = .right
        } else {
            eventType = .mouseMoved
            button = .left
        }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: next, mouseButton: button) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func moveMouseNormalized(nx: Double, ny: Double) {
        let bounds = activeDisplayBounds()
        let x = bounds.minX + min(max(nx, 0), 1) * max(bounds.width - 1, 1)
        let y = bounds.minY + min(max(ny, 0), 1) * max(bounds.height - 1, 1)
        let next = CGPoint(x: x, y: y)
        let eventType: CGEventType = leftButtonDown ? .leftMouseDragged : .mouseMoved
        if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: next, mouseButton: .left) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseDown(button: String) {
        let loc = currentMouseLocation()
        let isRight = (button == "right")
        if isRight { rightButtonDown = true } else { leftButtonDown = true }
        let type: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let cgButton: CGMouseButton = isRight ? .right : .left
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: loc, mouseButton: cgButton) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseUp(button: String) {
        let loc = currentMouseLocation()
        let isRight = (button == "right")
        if isRight { rightButtonDown = false } else { leftButtonDown = false }
        let type: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = isRight ? .right : .left
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: loc, mouseButton: cgButton) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func click(button: String, count: Int = 1) {
        let loc = currentMouseLocation()
        let isRight = (button == "right")
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = isRight ? .right : .left

        for clickState in 1...max(1, min(count, 3)) {
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: loc, mouseButton: cgButton) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: loc, mouseButton: cgButton) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                up.post(tap: .cghidEventTap)
            }
        }
    }

    func scroll(dx: Double, dy: Double) {
        if let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(dy),
            wheel2: Int32(dx),
            wheel3: 0
        ) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func typeText(_ text: String) {
        guard !text.isEmpty else { return }
        let utf16 = Array(text.utf16)
        let chunkSize = 16
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + chunkSize, utf16.count)
            var slice = Array(utf16[offset..<end])
            if let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                keyDown.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                keyUp.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                keyDown.post(tap: .cghidEventTap)
                keyUp.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    func pressKey(code: String, modifiers: [String]) {
        guard let keyCode = Self.keyCodeMap[code.lowercased()] else { return }
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            default: break
            }
        }
        if let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            keyDown.flags = flags
            keyUp.flags = flags
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "enter": 36, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "tab": 48, "space": 49, "`": 50,
        "backspace": 51, "delete": 51,
        "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117
    ]
}
