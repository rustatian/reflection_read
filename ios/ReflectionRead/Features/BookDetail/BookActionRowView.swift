import SwiftUI

struct BookActionRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let text: String
    let isCompleted: Bool
    let isReadOnly: Bool
    let onToggle: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        HStack(alignment: .center, spacing: 6) {
            Button(action: onToggle) {
                Image(systemName: isCompleted ? "checkmark.square.fill" : "square")
                    .font(.system(.title3, design: .default, weight: .medium))
                    .foregroundStyle(isCompleted ? palette.reflectionActionIcon : palette.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly)
            .accessibilityLabel(isCompleted ? "Mark incomplete: \(text)" : "Mark complete: \(text)")

            Text(text)
                .font(AppTypography.subheadline)
                .foregroundStyle(isCompleted ? palette.textSecondary : palette.textPrimary)
                .strikethrough(isCompleted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !isReadOnly {
                Menu {
                    Button("Edit action", systemImage: "pencil", action: onEdit)
                    Button("Delete action", systemImage: "trash", role: .destructive, action: onDelete)
                } label: {
                    Label("Action options", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
            }
        }
    }
}
