import SwiftUI

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let isPressed = configuration.isPressed && isEnabled
        let fill: Color =
            if isEnabled {
                isPressed ? palette.buttonPressed : palette.buttonBackground
            } else {
                palette.surfaceSecondary
            }
        let foreground = isEnabled ? palette.onAccent : palette.textSecondary

        configuration.label
            .font(.system(.body, design: .default, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .padding(.horizontal, 20)
            .background {
                Capsule()
                    .fill(fill)
            }
            .scaleEffect(isPressed && !reduceMotion ? 0.99 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
