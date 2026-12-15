import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Optional CGEventTap interceptor for macOS system-reserved shortcuts (e.g. ⌘Tab, ⌘Space, ⌃↑, ⌃←/→)
/// when the client window is active and immersive KVM mode is enabled.
/// Always preserves ⌃⌥Esc as a local escape hatch.
final class SystemShortcutInterceptor {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isEnabled: Bool = false

    /// Return true only when the remote viewport is actively focused and capturing keyboard input.
    var shouldIntercept: (() -> Bool)?
    /// Forward intercepted key event to the remote Mac mini.
    var onForwardKeyEvent: ((_ code: String, _ down: Bool, _ modifiers: [String]) -> Void)?
    /// Triggered when the user presses ⌃⌥Esc.
    var onEscapeHatch: (() -> Void)?

    static func isAccessibilityGranted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func start() -> Bool {
        if eventTap != nil {
            isEnabled = true
            return true
        }
        guard Self.isAccessibilityGranted(prompt: false) else {
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let interceptor = Unmanaged<SystemShortcutInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleTapEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        isEnabled = true
        return true
    }

    func stop() {
        isEnabled = false
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    deinit {
        stop()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap, isEnabled {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard isEnabled, let should = shouldIntercept, should() else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        // Escape hatch: Control + Option + Escape always stays local to release KVM capture
        if keyCode == 53 && flags.contains(.maskControl) && flags.contains(.maskAlternate) {
            if type == .keyDown {
                DispatchQueue.main.async { [weak self] in
                    self?.onEscapeHatch?()
                }
            }
            return nil
        }

        // Only intercept system-reserved shortcuts here; normal keys are handled cleanly by the view's local monitor.
        let isCmdTab = (keyCode == 48 && flags.contains(.maskCommand))
        let isCmdSpace = (keyCode == 49 && flags.contains(.maskCommand))
        let isCmdGrave = (keyCode == 50 && flags.contains(.maskCommand))
        let isCtrlSpace = (keyCode == 49 && flags.contains(.maskControl))
        let isCtrlArrow = ([123, 124, 125, 126].contains(keyCode) && flags.contains(.maskControl))
        let isCmdOptEsc = (keyCode == 53 && flags.contains(.maskCommand) && flags.contains(.maskAlternate))

        guard isCmdTab || isCmdSpace || isCmdGrave || isCtrlSpace || isCtrlArrow || isCmdOptEsc else {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown || type == .keyUp {
            if let name = KeyMapper.keyName(for: keyCode) {
                let mods = KeyMapper.modifiers(from: flags)
                onForwardKeyEvent?(name, type == .keyDown, mods)
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }
}
