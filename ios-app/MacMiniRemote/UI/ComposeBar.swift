import SwiftUI

/// Text compose bar backed by a native text field, so the iOS IME (Pinyin, handwriting) and
/// dictation can finish composition before the final text is injected into the Mac's focused window.
struct ComposeBar: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var text = ""
    @FocusState private var focused: Bool
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button {
                focused = false
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(.white.opacity(0.8))
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭文本输入")

            // Single-line field so the return key submits instead of inserting a newline.
            TextField("输入文字发送到 Mac（支持中文与听写）", text: $text)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            Button {
                model.preferences.sendEnterAfterCompose.toggle()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 14, weight: .bold))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(model.preferences.sendEnterAfterCompose ? Color.black : Color.white.opacity(0.8))
                    .background(model.preferences.sendEnterAfterCompose ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.white.opacity(0.12)),
                                in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("发送后自动回车")
            .accessibilityAddTraits(model.preferences.sendEnterAfterCompose ? .isSelected : [])

            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(.black)
                    .background(text.isEmpty ? AnyShapeStyle(Color.gray) : AnyShapeStyle(Color.accentColor), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(text.isEmpty)
            .accessibilityLabel("发送")
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .frame(maxWidth: 820)
        .onAppear { focused = true }
    }

    private func send() {
        let payload = text
        guard !payload.isEmpty else { return }
        model.sendComposedText(payload)
        text = ""
        focused = true
    }
}
