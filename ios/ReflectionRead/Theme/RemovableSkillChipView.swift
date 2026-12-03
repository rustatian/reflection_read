import SwiftUI

struct RemovableSkillChipView: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let onRemove: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        Button(action: onRemove) {
            HStack(spacing: 6) {
                Text(title)
                    .font(AppTypography.chip)
                    .foregroundStyle(palette.chipForeground)
                    .lineLimit(1)

                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(minHeight: 36)
            .background {
                Capsule()
                    .fill(palette.chipBackground)
                    .stroke(palette.border.opacity(0.6), lineWidth: 1)
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(title)")
    }
}
