import SwiftUI

/// Shared metrics and colors for the controls that float above the remote screen.
enum Theme {
    static let controlSize: CGFloat = 44
    static let keyHeight: CGFloat = 38
    static let keyRadius: CGFloat = 9
    static let panelRadius: CGFloat = 16
    static let barMaxWidth: CGFloat = 820

    static let controlFill = Color.white.opacity(0.13)
    static let hairline = Color.white.opacity(0.12)
    static let recording = Color.red

    static let panelSpring = Animation.spring(duration: 0.28)
}

private struct FloatingSurface<S: InsettableShape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}

extension View {
    func floatingPanel() -> some View {
        modifier(FloatingSurface(shape: RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)))
    }

    func floatingCapsule() -> some View {
        modifier(FloatingSurface(shape: Capsule()))
    }
}
