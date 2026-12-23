import SwiftUI

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AccentCapsuleButtonStyle(
            horizontalPadding: 20,
            verticalPadding: 15,
            minHeight: 44,
            fillsWidth: true
        )
        .makeBody(configuration: configuration)
        .font(.system(.body, design: .default, weight: .semibold))
    }
}
