import UIKit
import Combine

/// Routes keyboard input to the Mac:
/// - Hardware keyboard presses -> `key_event` down/up passthrough (Mac-side IME handles composition).
/// - Software keyboard characters -> `text` injection, or `key` + modifiers while a sticky modifier is armed.
/// Must be used on the main thread.
final class KeyboardForwarder: ObservableObject {
    weak var client: RemoteClient?

    /// Modifiers armed from the on-screen key bar (⌘ ⌃ ⌥ ⇧): one-shot unless also locked.
    @Published private(set) var stickyModifiers: Set<String> = []
    /// Subset of `stickyModifiers` that stays armed until switched off.
    @Published private(set) var lockedModifiers: Set<String> = []

    private var heldModifiers: Set<String> = []
    private var heldKeys: Set<String> = []

    static let modifierOrder = ["cmd", "ctrl", "opt", "shift"]

    // MARK: - Sticky modifiers

    /// Cycles off -> next key only -> locked -> off.
    func cycleSticky(_ modifier: String) {
        if lockedModifiers.contains(modifier) {
            lockedModifiers.remove(modifier)
            stickyModifiers.remove(modifier)
        } else if stickyModifiers.contains(modifier) {
            lockedModifiers.insert(modifier)
        } else {
            stickyModifiers.insert(modifier)
        }
    }

    func clearSticky() {
        if !lockedModifiers.isEmpty {
            lockedModifiers.removeAll()
        }
        disarmOneShot()
    }

    private func disarmOneShot() {
        if stickyModifiers != lockedModifiers {
            stickyModifiers = lockedModifiers
        }
    }

    /// Returns `extra` merged with the armed sticky modifiers and disarms the one-shot ones.
    func consumeModifiers(merging extra: [String] = []) -> [String] {
        var merged = Set(extra)
        merged.formUnion(stickyModifiers)
        disarmOneShot()
        return Self.modifierOrder.filter { merged.contains($0) }
    }

    // MARK: - Software keyboard

    func insertText(_ text: String) {
        guard let client, !text.isEmpty else { return }
        if text == "\n" || text == "\r" {
            client.sendKey(code: "enter", modifiers: consumeModifiers())
            return
        }
        if !stickyModifiers.isEmpty, text.count == 1, let ch = text.first, let name = HIDKeyMapper.keyName(forCharacter: ch) {
            var mods = consumeModifiers()
            // Uppercase letters typed with a modifier imply shift (e.g. ⌘⇧Z via "Z").
            if ch.isLetter, ch.isUppercase, !mods.contains("shift") {
                mods.append("shift")
            }
            client.sendKey(code: name, modifiers: mods)
            return
        }
        disarmOneShot()
        client.sendText(text)
    }

    func deleteBackward() {
        client?.sendKey(code: "backspace", modifiers: consumeModifiers())
    }

    func sendKey(_ code: String, modifiers: [String] = []) {
        client?.sendKey(code: code, modifiers: consumeModifiers(merging: modifiers))
    }

    // MARK: - Hardware keyboard

    /// Forwards hardware presses and returns the presses that were not handled (pass to `super`).
    func handlePresses(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        guard let client else { return presses }
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else {
                unhandled.insert(press)
                continue
            }
            if let mod = HIDKeyMapper.modifierName(for: key.keyCode) {
                if down {
                    guard !heldModifiers.contains(mod) else { continue }
                    heldModifiers.insert(mod)
                } else {
                    guard heldModifiers.contains(mod) else { continue }
                    heldModifiers.remove(mod)
                }
                client.sendKeyEvent(code: mod, down: down)
                continue
            }
            guard let name = HIDKeyMapper.keyName(for: key.keyCode) else {
                unhandled.insert(press)
                continue
            }
            if down {
                heldKeys.insert(name)
                let mods = stickyModifiers.isEmpty ? nil : consumeModifiers()
                client.sendKeyEvent(code: name, down: true, modifiers: mods)
            } else {
                heldKeys.remove(name)
                client.sendKeyEvent(code: name, down: false)
            }
        }
        return unhandled
    }

    /// Releases every key this device believes is held (focus loss, backgrounding, disconnect).
    func releaseAllHeld() {
        guard let client else {
            heldKeys.removeAll()
            heldModifiers.removeAll()
            return
        }
        for key in heldKeys {
            client.sendKeyEvent(code: key, down: false)
        }
        for mod in heldModifiers {
            client.sendKeyEvent(code: mod, down: false)
        }
        heldKeys.removeAll()
        heldModifiers.removeAll()
    }
}

/// Invisible first responder that summons the software keyboard and streams keystrokes to the Mac.
/// Plain `UIKeyInput` (no marked text) keeps every keystroke real-time; Chinese input goes through
/// the compose bar instead, where the iOS IME can finish composition before sending.
final class RemoteKeyInputView: UIView, UIKeyInput {
    weak var forwarder: KeyboardForwarder?
    var onFocusChange: ((Bool) -> Void)?

    // UITextInputTraits
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default
    var enablesReturnKeyAutomatically: Bool = false

    override var canBecomeFirstResponder: Bool { true }

    // The system three-finger undo/copy gestures would swallow the Spaces swipes on the viewport.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    // Always report text so backspace keeps firing on an "empty" field.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        forwarder?.insertText(text)
    }

    func deleteBackward() {
        forwarder?.deleteBackward()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forwarder?.handlePresses(presses, down: true) ?? presses
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forwarder?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forwarder?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}
