import SwiftUI

struct AccentCapsuleButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.isEnabled) private var isEnabled

    let horizontalPadding: CGFloat
    let minHeight: CGFloat
    var fillsWidth = false

    func makeBody(configuration: Configuration) -> some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let fill: Color =
            if isEnabled {
                configuration.isPressed ? palette.buttonPressed : palette.buttonBackground
            } else {
                palette.surfaceSecondary
            }
        let foreground = isEnabled ? palette.onAccent : palette.textSecondary

        configuration.label
            .foregroundStyle(foreground)
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: minHeight)
            .background {
                Capsule()
                    .fill(fill)
            }
    }
}
