import SwiftUI

struct AccentCapsuleButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 20
    var verticalPadding: CGFloat = 10
    var minHeight: CGFloat = 44
    var fillsWidth = false

    func makeBody(configuration: Configuration) -> some View {
        AccentCapsuleButtonBody(
            label: configuration.label,
            isPressed: configuration.isPressed,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            minHeight: minHeight,
            fillsWidth: fillsWidth
        )
    }
}

private struct AccentCapsuleButtonBody<Label: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let label: Label
    let isPressed: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let minHeight: CGFloat
    let fillsWidth: Bool

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let activePress = isPressed && isEnabled
        let colors = palette.buttonColors(isEnabled: isEnabled, isPressed: activePress)

        label
            .foregroundStyle(colors.foreground)
            .tint(colors.foreground)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: minHeight)
            .background {
                Capsule()
                    .fill(colors.fill)
            }
            .contentShape(.capsule)
            .scaleEffect(activePress && !reduceMotion ? 0.99 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activePress)
    }
}
