import SwiftUI

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        configuration.label
            .font(.system(.body, design: .default, weight: .semibold))
            .foregroundStyle(palette.onAccent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .padding(.horizontal, 20)
            .background {
                Capsule()
                    .fill(palette.accentGradient)
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1.0) : 0.5)
            .scaleEffect(configuration.isPressed ? 0.99 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
