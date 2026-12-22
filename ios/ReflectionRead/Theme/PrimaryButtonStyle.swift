import SwiftUI

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AccentCapsuleButtonBody(
            label: configuration.label.font(.system(.body, design: .default, weight: .semibold)),
            isPressed: configuration.isPressed,
            horizontalPadding: 20,
            verticalPadding: 15,
            minHeight: 44,
            fillsWidth: true
        )
    }
}
