import SwiftUI

/// Horizontally scrolling special-key bar: sticky modifiers (⌘ ⌃ ⌥ ⇧), navigation/editing keys,
/// function keys and the Vibe Coding shortcuts used on pad-app.
struct KeyBarView: View {
    @EnvironmentObject private var model: AppViewModel
    @ObservedObject var keyboard: KeyboardForwarder
    @State private var page: Page = .keys

    private enum Page: String, CaseIterable {
        case keys = "按键"
        case shortcuts = "快捷"
        case function = "F1–F12"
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
                    .frame(width: 52, height: 36)
                    .background(Color.accentColor.opacity(0.25), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: 820)
    }

    private var modifierKeys: some View {
        ForEach([("cmd", "⌘"), ("ctrl", "⌃"), ("opt", "⌥"), ("shift", "⇧")], id: \.0) { mod, symbol in
            let armed = keyboard.stickyModifiers.contains(mod)
            Button {
                keyboard.toggleSticky(mod)
                UISelectionFeedbackGenerator().selectionChanged()
            } label: {
                Text(symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 38, height: 36)
                    .foregroundStyle(armed ? Color.black : Color.white)
                    .background(armed ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.white.opacity(0.14)),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(mod) 修饰键")
            .accessibilityAddTraits(armed ? .isSelected : [])
        }
    }

    @ViewBuilder
    private var navigationKeys: some View {
        key("esc", "escape")
        key("tab", "tab")
        key("⌫", "backspace")
        key("⏎", "enter")
        key("←", "left")
        key("↑", "up")
        key("↓", "down")
        key("→", "right")
        key("⌦", "forwarddelete")
        key("home", "home")
        key("end", "end")
        key("pgup", "pageup")
        key("pgdn", "pagedown")
        key("space", "space")
    }

    @ViewBuilder
    private var shortcutKeys: some View {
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
        key("⌘W", "w", ["cmd"])
        key("⌘T", "t", ["cmd"])
        key("⌘Tab", "tab", ["cmd"])
        key("⌘Space", "space", ["cmd"])
        key("⌘⌫", "backspace", ["cmd"])
        key("⌥←", "left", ["opt"])
        key("⌥→", "right", ["opt"])
    }

    @ViewBuilder
    private var functionKeys: some View {
        ForEach(1...12, id: \.self) { i in
            key("F\(i)", "f\(i)")
        }
    }

    private func key(_ title: String, _ code: String, _ modifiers: [String] = []) -> some View {
        Button {
            model.sendRemoteKey(code, modifiers: modifiers)
            if model.preferences.hapticsEnabled {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .padding(.horizontal, 10)
                .frame(minWidth: 40, minHeight: 36)
                .foregroundStyle(.white)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
