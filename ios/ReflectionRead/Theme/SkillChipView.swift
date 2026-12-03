import SwiftUI

struct SkillChipView: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        Text(title)
            .font(AppTypography.chip)
            .foregroundStyle(palette.chipForeground)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background {
                Capsule()
                    .fill(palette.chipBackground)
            }
    }
}
