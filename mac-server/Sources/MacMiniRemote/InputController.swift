import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

struct DisplayInfo: Identifiable, Hashable {
    let index: Int
    let id: CGDirectDisplayID
    let name: String
    let frame: CGRect

    var x: Int { Int(frame.origin.x) }
    var y: Int { Int(frame.origin.y) }
    var width: Int { Int(frame.width) }
    var height: Int { Int(frame.height) }
}

final class InputController {
    private let eventSource: CGEventSource? = CGEventSource(stateID: .hidSystemState)
        ?? CGEventSource(stateID: .combinedSessionState)
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var middleButtonDown = false
    private var activeModifiers: CGEventFlags = []
    private var pressedKeys: Set<CGKeyCode> = []
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var lastCursorPos: CGPoint? = nil
    private var lastCursorPosTime: CFAbsoluteTime = 0
    private var lastClickTime: CFAbsoluteTime = 0
    private var lastClickPos: CGPoint = .zero
    private var lastClickButton: String = ""
    private var clickStateCount: Int64 = 1
    private var currentMouseEventNumber: Int64 = 0

    // 120Hz smooth-scroll interpolator (turns quantized wheel ticks into silky continuous scrolling)
    private let scrollLock = NSLock()
    private let scrollQueue = DispatchQueue(label: "com.macminiremote.smoothscroll", qos: .userInteractive)
    private var scrollTimer: DispatchSourceTimer?
    private var pendingScrollX: Double = 0
    private var pendingScrollY: Double = 0
    private var scrollFracX: Double = 0
    private var scrollFracY: Double = 0
    private var directScrollFracX: Double = 0
    private var directScrollFracY: Double = 0
    private var scrollPhaseActive: Bool = false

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
        if let pos = lastCursorPos, (CFAbsoluteTimeGetCurrent() - lastCursorPosTime) < 0.25 {
            return pos
        }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private func recordCursorLocation(_ point: CGPoint) {
        lastCursorPos = point
        lastCursorPosTime = CFAbsoluteTimeGetCurrent()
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
        recordCursorLocation(next)
        let eventType: CGEventType
        let button: CGMouseButton
        let buttonNumber: Int64
        let isDragging: Bool
        if leftButtonDown {
            eventType = .leftMouseDragged
            button = .left
            buttonNumber = 0
            isDragging = true
        } else if rightButtonDown {
            eventType = .rightMouseDragged
            button = .right
            buttonNumber = 1
            isDragging = true
        } else if middleButtonDown {
            eventType = .otherMouseDragged
            button = .center
            buttonNumber = 2
            isDragging = true
        } else {
            eventType = .mouseMoved
            button = .left
            buttonNumber = 0
            isDragging = false
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: next, mouseButton: button) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            if isDragging {
                ev.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
                ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                ev.setIntegerValueField(.mouseEventClickState, value: clickStateCount)
            }
            ev.flags = activeModifiers
            ev.post(tap: .cghidEventTap)
        }
    }

    func moveMouseNormalized(nx: Double, ny: Double) {
        let prev = currentMouseLocation()
        let bounds = Self.allDisplaysUnionBounds()
        let x = bounds.minX + min(max(nx, 0), 1) * max(bounds.width - 1, 1)
        let y = bounds.minY + min(max(ny, 0), 1) * max(bounds.height - 1, 1)
        let next = clampedToAllDisplays(CGPoint(x: x, y: y))
        recordCursorLocation(next)
        let eventType: CGEventType
        let button: CGMouseButton
        let buttonNumber: Int64
        let isDragging: Bool
        if leftButtonDown {
            eventType = .leftMouseDragged
            button = .left
            buttonNumber = 0
            isDragging = true
        } else if rightButtonDown {
            eventType = .rightMouseDragged
            button = .right
            buttonNumber = 1
            isDragging = true
        } else if middleButtonDown {
            eventType = .otherMouseDragged
            button = .center
            buttonNumber = 2
            isDragging = true
        } else {
            eventType = .mouseMoved
            button = .left
            buttonNumber = 0
            isDragging = false
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: next, mouseButton: button) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64((next.x - prev.x).rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64((next.y - prev.y).rounded()))
            if isDragging {
                ev.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
                ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                ev.setIntegerValueField(.mouseEventClickState, value: clickStateCount)
            }
            ev.flags = activeModifiers
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseDown(button: String) {
        let loc = currentMouseLocation()
        let now = CFAbsoluteTimeGetCurrent()
        let dist = hypot(loc.x - lastClickPos.x, loc.y - lastClickPos.y)
        if button == lastClickButton && (now - lastClickTime) < 0.45 && dist < 8.0 {
            clickStateCount = min(clickStateCount + 1, 3)
        } else {
            clickStateCount = 1
        }
        lastClickTime = now
        lastClickPos = loc
        lastClickButton = button
        currentMouseEventNumber += 1

        let type: CGEventType
        let cgButton: CGMouseButton
        let buttonNumber: Int64
        if button == "right" {
            rightButtonDown = true
            type = .rightMouseDown
            cgButton = .right
            buttonNumber = 1
        } else if button == "middle" {
            middleButtonDown = true
            type = .otherMouseDown
            cgButton = .center
            buttonNumber = 2
        } else {
            leftButtonDown = true
            type = .leftMouseDown
            cgButton = .left
            buttonNumber = 0
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: loc, mouseButton: cgButton) {
            ev.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
            ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
            ev.setIntegerValueField(.mouseEventClickState, value: clickStateCount)
            ev.flags = activeModifiers
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseUp(button: String) {
        let loc = currentMouseLocation()
        let type: CGEventType
        let cgButton: CGMouseButton
        let buttonNumber: Int64
        if button == "right" {
            rightButtonDown = false
            type = .rightMouseUp
            cgButton = .right
            buttonNumber = 1
        } else if button == "middle" {
            middleButtonDown = false
            type = .otherMouseUp
            cgButton = .center
            buttonNumber = 2
        } else {
            leftButtonDown = false
            type = .leftMouseUp
            cgButton = .left
            buttonNumber = 0
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: loc, mouseButton: cgButton) {
            ev.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
            ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
            ev.setIntegerValueField(.mouseEventClickState, value: clickStateCount)
            ev.flags = activeModifiers
            ev.post(tap: .cghidEventTap)
        }
    }

    func click(button: String, count: Int = 1) {
        let loc = currentMouseLocation()
        let downType: CGEventType
        let upType: CGEventType
        let cgButton: CGMouseButton
        let buttonNumber: Int64
        if button == "right" {
            downType = .rightMouseDown
            upType = .rightMouseUp
            cgButton = .right
            buttonNumber = 1
        } else if button == "middle" {
            downType = .otherMouseDown
            upType = .otherMouseUp
            cgButton = .center
            buttonNumber = 2
        } else {
            downType = .leftMouseDown
            upType = .leftMouseUp
            cgButton = .left
            buttonNumber = 0
        }

        for clickState in 1...max(1, min(count, 3)) {
            currentMouseEventNumber += 1
            if let down = CGEvent(mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: loc, mouseButton: cgButton) {
                down.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
                down.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                down.flags = activeModifiers
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: loc, mouseButton: cgButton) {
                up.setIntegerValueField(.mouseEventNumber, value: currentMouseEventNumber)
                up.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                up.flags = activeModifiers
                up.post(tap: .cghidEventTap)
            }
        }
    }

    func scroll(dx: Double, dy: Double, precise: Bool = false) {
        guard dx != 0 || dy != 0 else { return }
        if precise {
            scrollLock.lock()
            let timer = scrollTimer
            scrollTimer = nil
            pendingScrollX = 0
            pendingScrollY = 0
            scrollFracX = 0
            scrollFracY = 0
            scrollPhaseActive = false

            // Reset sub-pixel accumulator immediately on direction reversal
            if (dx > 0 && directScrollFracX < 0) || (dx < 0 && directScrollFracX > 0) {
                directScrollFracX = 0
            }
            if (dy > 0 && directScrollFracY < 0) || (dy < 0 && directScrollFracY > 0) {
                directScrollFracY = 0
            }
            directScrollFracX += dx
            directScrollFracY += dy
            let emitX = Int32(directScrollFracX.rounded(.towardZero))
            let emitY = Int32(directScrollFracY.rounded(.towardZero))
            directScrollFracX -= Double(emitX)
            directScrollFracY -= Double(emitY)
            scrollLock.unlock()

            timer?.cancel()
            if emitX != 0 || emitY != 0 {
                postScrollEvent(pixelX: emitX, pixelY: emitY)
            }
            return
        }

        scrollLock.lock()
        directScrollFracX = 0
        directScrollFracY = 0
        // If user reverses direction, cancel residual glide in opposite direction immediately
        if (dx > 0 && pendingScrollX < 0) || (dx < 0 && pendingScrollX > 0) {
            pendingScrollX = 0
            scrollFracX = 0
        }
        if (dy > 0 && pendingScrollY < 0) || (dy < 0 && pendingScrollY > 0) {
            pendingScrollY = 0
            scrollFracY = 0
        }
        pendingScrollX += dx
        pendingScrollY += dy
        // Cap backlog so fast free-spins never lag behind stopping while preserving high-speed flicks
        pendingScrollX = min(max(pendingScrollX, -3600), 3600)
        pendingScrollY = min(max(pendingScrollY, -3600), 3600)
        let needsStart = (scrollTimer == nil)
        scrollLock.unlock()

        if needsStart {
            startSmoothScrollTimer()
        }
    }

    private func startSmoothScrollTimer() {
        scrollQueue.async { [weak self] in
            guard let self else { return }
            self.scrollLock.lock()
            if self.scrollTimer != nil {
                self.scrollLock.unlock()
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: self.scrollQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                self?.tickSmoothScroll()
            }
            self.scrollTimer = timer
            self.scrollLock.unlock()
            timer.resume()
        }
    }

    private func tickSmoothScroll() {
        scrollLock.lock()
        let remX = pendingScrollX
        let remY = pendingScrollY
        if abs(remX) < 0.35 && abs(remY) < 0.35 {
            // Fold tiny remaining pending delta into fractional accumulator instead of dropping it
            scrollFracX += pendingScrollX
            scrollFracY += pendingScrollY
            pendingScrollX = 0
            pendingScrollY = 0
            let emitX = Int32(scrollFracX.rounded(.towardZero))
            let emitY = Int32(scrollFracY.rounded(.towardZero))
            scrollFracX -= Double(emitX)
            scrollFracY -= Double(emitY)
            scrollPhaseActive = false
            let timer = scrollTimer
            scrollTimer = nil
            scrollLock.unlock()
            timer?.cancel()
            if emitX != 0 || emitY != 0 {
                postScrollEvent(pixelX: emitX, pixelY: emitY)
            }
            return
        }

        // Exponential easing: ~26% per 8ms frame -> responsive yet silky smooth
        let gain = 0.26
        var stepX = remX * gain
        var stepY = remY * gain
        if abs(remX) >= 0.35 && abs(stepX) < 0.8 {
            stepX = remX > 0 ? min(remX, 0.8) : max(remX, -0.8)
        }
        if abs(remY) >= 0.35 && abs(stepY) < 0.8 {
            stepY = remY > 0 ? min(remY, 0.8) : max(remY, -0.8)
        }

        pendingScrollX -= stepX
        pendingScrollY -= stepY

        scrollFracX += stepX
        scrollFracY += stepY
        let emitX = Int32(scrollFracX.rounded(.towardZero))
        let emitY = Int32(scrollFracY.rounded(.towardZero))
        scrollFracX -= Double(emitX)
        scrollFracY -= Double(emitY)
        scrollPhaseActive = true
        scrollLock.unlock()

        if emitX != 0 || emitY != 0 {
            postScrollEvent(pixelX: emitX, pixelY: emitY)
        }
    }

    private func postScrollEvent(pixelX: Int32, pixelY: Int32) {
        if let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: pixelY,
            wheel2: pixelX,
            wheel3: 0
        ) {
            ev.location = currentMouseLocation()
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pixelY))
            ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pixelX))
            ev.flags = activeModifiers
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
            if let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
               let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                keyDown.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                keyUp.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                keyDown.post(tap: .cghidEventTap)
                keyUp.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    private func modifierFlags(from modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "fn", "function", "globe": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        return flags
    }

    private func intrinsicFlags(for loweredCode: String) -> CGEventFlags {
        if Self.functionKeyNames.contains(loweredCode) {
            return .maskSecondaryFn
        }
        if Self.arrowKeyNames.contains(loweredCode) {
            return [.maskSecondaryFn, .maskNumericPad]
        }
        if Self.numpadKeyNames.contains(loweredCode) {
            return .maskNumericPad
        }
        return []
    }

    func pressKey(code: String, modifiers: [String]) {
        let lowered = code.lowercased()
        if let modInfo = Self.modifierKeyMap[lowered] {
            let baseFlags = activeModifiers.union(modifierFlags(from: modifiers))
            let downFlags = baseFlags.union(modInfo.flag)
            if let downEv = CGEvent(keyboardEventSource: eventSource, virtualKey: modInfo.keyCode, keyDown: true),
               let upEv = CGEvent(keyboardEventSource: eventSource, virtualKey: modInfo.keyCode, keyDown: false) {
                downEv.type = .flagsChanged
                downEv.flags = downFlags
                upEv.type = .flagsChanged
                upEv.flags = baseFlags
                downEv.post(tap: .cghidEventTap)
                upEv.post(tap: .cghidEventTap)
            }
            return
        }
        guard let keyCode = Self.keyCodeMap[lowered] else { return }
        var flags = modifierFlags(from: modifiers)
        flags.formUnion(intrinsicFlags(for: lowered))
        if let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
           let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            keyDown.flags = flags
            keyUp.flags = flags
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
    }

    func keyEvent(code: String, down: Bool, modifiers: [String]? = nil) {
        let lowered = code.lowercased()

        // Handle modifier keys via flagsChanged so held modifiers also apply to mouse clicks/drags
        if let modInfo = Self.modifierKeyMap[lowered] {
            if down {
                activeModifiers.insert(modInfo.flag)
            } else {
                activeModifiers.remove(modInfo.flag)
            }
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: modInfo.keyCode, keyDown: down) {
                ev.type = .flagsChanged
                ev.flags = activeModifiers
                ev.post(tap: .cghidEventTap)
            }
            return
        }

        guard let keyCode = Self.keyCodeMap[lowered] else { return }
        var flags = activeModifiers
        if let modifiers {
            flags.formUnion(modifierFlags(from: modifiers))
        }
        flags.formUnion(intrinsicFlags(for: lowered))
        if down {
            pressedKeys.insert(keyCode)
        } else {
            pressedKeys.remove(keyCode)
        }
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: down) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func releaseAllInputs() {
        scrollLock.lock()
        pendingScrollX = 0
        pendingScrollY = 0
        scrollFracX = 0
        scrollFracY = 0
        directScrollFracX = 0
        directScrollFracY = 0
        scrollPhaseActive = false
        let timer = scrollTimer
        scrollTimer = nil
        scrollLock.unlock()
        timer?.cancel()

        if leftButtonDown {
            mouseUp(button: "left")
        }
        if rightButtonDown {
            mouseUp(button: "right")
        }
        if middleButtonDown {
            mouseUp(button: "middle")
        }
        let keysToRelease = pressedKeys
        pressedKeys.removeAll()
        for keyCode in keysToRelease {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
        if !activeModifiers.isEmpty {
            var remainingFlags = activeModifiers
            activeModifiers = []
            let canonicalModifiers: [(keyCode: CGKeyCode, flag: CGEventFlags)] = [
                (59, .maskControl),
                (58, .maskAlternate),
                (56, .maskShift),
                (55, .maskCommand),
                (63, .maskSecondaryFn)
            ]
            for mod in canonicalModifiers where remainingFlags.contains(mod.flag) {
                remainingFlags.remove(mod.flag)
                if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: mod.keyCode, keyDown: false) {
                    ev.type = .flagsChanged
                    ev.flags = remainingFlags
                    ev.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private static let functionKeyNames: Set<String> = [
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10",
        "f11", "f12", "f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20",
        "home", "end", "pageup", "pagedown", "forwarddelete", "insert"
    ]

    private static let arrowKeyNames: Set<String> = [
        "left", "right", "up", "down"
    ]

    private static let numpadKeyNames: Set<String> = [
        "numlock",
        "numpad0", "numpad1", "numpad2", "numpad3", "numpad4",
        "numpad5", "numpad6", "numpad7", "numpad8", "numpad9",
        "numpad_dot", "numpad_multiply", "numpad_add",
        "numpad_divide", "numpad_enter", "numpad_subtract", "numpad_equals"
    ]

    private static let modifierKeyMap: [String: (keyCode: CGKeyCode, flag: CGEventFlags)] = [
        "cmd": (55, .maskCommand),
        "command": (55, .maskCommand),
        "meta": (55, .maskCommand),
        "shift": (56, .maskShift),
        "opt": (58, .maskAlternate),
        "option": (58, .maskAlternate),
        "alt": (58, .maskAlternate),
        "ctrl": (59, .maskControl),
        "control": (59, .maskControl),
        "fn": (63, .maskSecondaryFn),
        "function": (63, .maskSecondaryFn),
        "globe": (63, .maskSecondaryFn)
    ]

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
        "capslock": 57,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        "insert": 114,
        "numlock": 71,
        "numpad0": 82, "numpad1": 83, "numpad2": 84, "numpad3": 85, "numpad4": 86,
        "numpad5": 87, "numpad6": 88, "numpad7": 89, "numpad8": 91, "numpad9": 92,
        "numpad_dot": 65, "numpad_multiply": 67, "numpad_add": 69,
        "numpad_divide": 75, "numpad_enter": 76, "numpad_subtract": 78, "numpad_equals": 81,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117
    ]
}
