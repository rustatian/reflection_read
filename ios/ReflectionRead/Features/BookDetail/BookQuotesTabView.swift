import ReflectionReadCore
import SwiftUI

struct BookQuotesTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let quotes: [LocalQuote]
    let bookTitle: String
    @Binding var selectedSort: BookQuotesSort
    let onOpenQuote: (LocalQuote) -> Void
    let onEditQuote: (LocalQuote) -> Void
    let onCopyQuote: (LocalQuote) -> Void
    let onDeleteQuote: (LocalQuote) -> Void

    private var sortedQuotes: [LocalQuote] {
        selectedSort.sort(quotes)
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 12) {
            BookQuotesHeaderRow(
                quoteCount: quotes.count,
                selectedSort: $selectedSort,
                palette: palette,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )

            if isReadOnly && quotes.isEmpty {
                Text("No quotes saved on this device.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
            } else if quotes.isEmpty {
                EmptyQuotesCardView(palette: palette)
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(sortedQuotes, id: \.id) { quote in
                        BookQuoteCardView(
                            quote: quote,
                            bookTitle: bookTitle,
                            onOpen: { onOpenQuote(quote) },
                            onEdit: { onEditQuote(quote) },
                            onCopy: { onCopyQuote(quote) },
                            onDelete: { onDeleteQuote(quote) }
                        )
                    }
                }
            }
        }
    }
}

private struct BookQuotesHeaderRow: View {
    let quoteCount: Int
    @Binding var selectedSort: BookQuotesSort
    let palette: AppPalette
    let isAccessibilitySize: Bool

    var body: some View {
        if isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                titleText
                sortMenu
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack {
                    titleText
                        .fixedSize()
                    Spacer(minLength: 8)
                    sortMenu
                        .fixedSize()
                }

                VStack(alignment: .leading, spacing: 4) {
                    titleText
                    sortMenu
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var titleText: some View {
        Text("My quotes (\(quoteCount))")
            .font(AppTypography.cardTitle)
            .foregroundStyle(palette.textPrimary)
    }

    private var sortMenu: some View {
        Menu {
            ForEach(BookQuotesSort.allCases) { sort in
                Button {
                    selectedSort = sort
                } label: {
                    if selectedSort == sort {
                        Label(sort.menuTitle, systemImage: "checkmark")
                    } else {
                        Text(sort.menuTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("Sort: \(selectedSort.shortTitle)")
                    .font(AppTypography.footnote)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(palette.textSecondary)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
    }
}

private struct EmptyQuotesCardView: View {
    let palette: AppPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "quote.opening")
                    .font(.headline)
                    .foregroundStyle(palette.accentText)
                    .accessibilityHidden(true)

                Text("Save memorable passages")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            Text(
                "Tap Add quote below to keep your favorite passages, optional page or chapter location, and personal note."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }
}
