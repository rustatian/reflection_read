import SwiftUI

struct LegacyActionReviewRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let text: String
    let isReadOnly: Bool
    let onConfirm: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !isReadOnly {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        actionButtons(palette: palette)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        actionButtons(palette: palette)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 12, background: palette.surface)
    }

    @ViewBuilder
    private func actionButtons(palette: AppPalette) -> some View {
        Button(action: onConfirm) {
            Label("Confirm", systemImage: "checkmark")
                .font(.system(.footnote, design: .default, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Confirm action: \(text)")
        .accessibilityInputLabels(["Confirm"])

        Button(action: onEdit) {
            Label("Edit", systemImage: "pencil")
                .font(.system(.footnote, design: .default, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Edit action: \(text)")
        .accessibilityInputLabels(["Edit"])

        Button(role: .destructive, action: onRemove) {
            Label("Remove", systemImage: "trash")
                .font(.system(.footnote, design: .default, weight: .semibold))
                .foregroundStyle(palette.destructive)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove action: \(text)")
        .accessibilityInputLabels(["Remove"])
    }
}
