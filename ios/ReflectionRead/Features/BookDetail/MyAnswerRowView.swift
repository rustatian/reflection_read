import ReflectionReadCore
import SwiftUI

struct MyAnswerRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let question: String
    let answer: String
    let answeredAt: Date
    let isHighlighted: Bool
    let isReadOnly: Bool
    let onDelete: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let shape = RoundedRectangle(cornerRadius: 18)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Label {
                    Text(answeredAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .font(AppTypography.chip)
                        .foregroundStyle(palette.accentText)
                } icon: {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                        .accessibilityHidden(true)
                }

                Spacer(minLength: 8)

                if !isReadOnly {
                    Menu {
                        Button("Delete answer", systemImage: "trash", role: .destructive, action: onDelete)
                    } label: {
                        Label("Answer options", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                }
            }

            Text(question)
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Text(answer)
                .font(AppTypography.body)
                .foregroundStyle(palette.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(palette.canvas)
                .stroke(
                    isHighlighted ? palette.accent : palette.border,
                    lineWidth: isHighlighted ? 2 : 1
                )
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
    }
}
