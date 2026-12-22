import SwiftUI

/// Horizontally scrolling special-key bar: sticky modifiers (⌘ ⌃ ⌥ ⇧), navigation/editing keys,
/// function keys and the Vibe Coding shortcuts used on pad-app. Tap a modifier once for the next key only,
/// twice to lock it; hold a repeatable key to repeat it.
struct KeyBarView: View {
    @EnvironmentObject private var model: AppViewModel
    @ObservedObject var keyboard: KeyboardForwarder
    @State private var page: Page = .keys

    private enum Page: String, CaseIterable {
        case keys = "按键"
        case shortcuts = "快捷"
        case function = "F 键"
    }

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Picker("键位", selection: $page) {
                    ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Text(page.rawValue)
                    .font(.caption.weight(.bold))
                    .frame(width: 52, height: Theme.keyHeight)
                    .background(Color.accentColor.opacity(0.25), in: RoundedRectangle(cornerRadius: Theme.keyRadius, style: .continuous))
                    .foregroundStyle(.white)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    modifierKeys
                    Divider().frame(height: 26).overlay(.white.opacity(0.2))
                    switch page {
                    case .keys: navigationKeys
                    case .shortcuts: shortcutKeys
                    case .function: functionKeys
                    }
                }
                .padding(.trailing, 6)
            }
        }
        .padding(6)
        .floatingPanel()
        .frame(maxWidth: Theme.barMaxWidth)
    }

    private var modifierKeys: some View {
        ForEach([("cmd", "⌘", "Command"), ("ctrl", "⌃", "Control"), ("opt", "⌥", "Option"), ("shift", "⇧", "Shift")], id: \.0) { mod, symbol, name in
            let armed = keyboard.stickyModifiers.contains(mod)
            let locked = keyboard.lockedModifiers.contains(mod)
            Button {
                keyboard.cycleSticky(mod)
                if model.preferences.hapticsEnabled {
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            } label: {
                Text(symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: Theme.keyHeight)
                    .foregroundStyle(armed ? Color.black : Color.white)
                    .background(armed ? Color.accentColor : Theme.controlFill,
                                in: RoundedRectangle(cornerRadius: Theme.keyRadius, style: .continuous))
                    .overlay(alignment: .bottom) {
                        if locked {
                            Capsule().fill(.black).frame(width: 16, height: 2.5).padding(.bottom, 4)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityValue(locked ? "已锁定" : (armed ? "作用于下一个按键" : "未按下"))
            .accessibilityAddTraits(armed ? .isSelected : [])
        }
    }

    @ViewBuilder
    private var navigationKeys: some View {
        key("esc", "escape")
        key("tab", "tab")
        key("⌫", "backspace", repeats: true)
        key("⏎", "enter")
        key("←", "left", repeats: true)
        key("↑", "up", repeats: true)
        key("↓", "down", repeats: true)
        key("→", "right", repeats: true)
        key("⌦", "forwarddelete", repeats: true)
        key("home", "home")
        key("end", "end")
        key("pgup", "pageup")
        key("pgdn", "pagedown")
        key("space", "space")
    }

    @ViewBuilder
    private var shortcutKeys: some View {
        key("⌃↑", "up", ["ctrl"])
        key("⌃←", "left", ["ctrl"])
        key("⌃→", "right", ["ctrl"])
        key("⌘C", "c", ["cmd"])
        key("⌘V", "v", ["cmd"])
        key("⌘X", "x", ["cmd"])
        key("⌘Z", "z", ["cmd"])
        key("⇧⌘Z", "z", ["cmd", "shift"])
        key("⌘A", "a", ["cmd"])
        key("⌘S", "s", ["cmd"])
        key("⌘F", "f", ["cmd"])
        key("⌘K", "k", ["cmd"])
        key("⌘L", "l", ["cmd"])
        key("⌃C", "c", ["ctrl"])
        key("⌃D", "d", ["ctrl"])
        key("⌘W", "w", ["cmd"])
        key("⌘T", "t", ["cmd"])
        key("⌘Tab", "tab", ["cmd"])
        key("⌘Space", "space", ["cmd"])
        key("⇧⌘4", "4", ["cmd", "shift"])
        key("⌘⌫", "backspace", ["cmd"])
        key("⌥←", "left", ["opt"])
        key("⌥→", "right", ["opt"])
    }

    @ViewBuilder
    private var functionKeys: some View {
        ForEach(1...15, id: \.self) { i in
            key("F\(i)", "f\(i)")
        }
    }

    private func key(_ title: String, _ code: String, _ modifiers: [String] = [], repeats: Bool = false) -> some View {
        KeyButton(repeats: repeats) {
            model.sendRemoteKey(code, modifiers: modifiers)
        } onPress: {
            if model.preferences.hapticsEnabled {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .padding(.horizontal, 10)
                .frame(minWidth: 42, minHeight: Theme.keyHeight)
                .foregroundStyle(.white)
                .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: Theme.keyRadius, style: .continuous))
        }
        .accessibilityLabel(title)
    }
}

/// Button that optionally repeats while held, at the pace of a real keyboard. A tap acts on release, so
/// scrolling the bar never types.
private struct KeyButton<Label: View>: View {
    let repeats: Bool
    let action: () -> Void
    let onPress: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var repeatTask: Task<Void, Never>?
    @State private var didRepeat = false

    var body: some View {
        Button {
            if !didRepeat {
                onPress()
                action()
            }
        } label: {
            label()
        }
        .buttonStyle(PressTrackingStyle(onPressChange: pressChanged))
        .onDisappear { repeatTask?.cancel() }
    }

    private func pressChanged(_ pressed: Bool) {
        repeatTask?.cancel()
        repeatTask = nil
        guard pressed else { return }
        didRepeat = false
        guard repeats else { return }
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            didRepeat = true
            onPress()
            while !Task.isCancelled {
                action()
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }
}

private struct PressTrackingStyle: ButtonStyle {
    let onPressChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .onChange(of: configuration.isPressed) { _, pressed in onPressChange(pressed) }
    }
}
