import SwiftUI

struct BookDetailSheetHeaderView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let title: String
    let systemImage: String
    let bookTitle: String
    var isCloseDisabled = false
    let onClose: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                Label(title, systemImage: systemImage)
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer(minLength: 8)

                Button(action: onClose) {
                    Label("Close", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceSecondary, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .disabled(isCloseDisabled)
            }

            Label(bookTitle, systemImage: "book")
                .font(AppTypography.footnote)
                .foregroundStyle(palette.accentText)
                .lineLimit(2)
        }
    }
}
