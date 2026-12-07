import ReflectionReadCore
import SwiftUI

struct BookQuoteCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let quote: LocalQuote
    let bookTitle: String
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    private var formattedQuote: String {
        QuoteFormValidator.formatDisplayQuote(quote.text)
    }

    private var displayLocation: String? {
        QuoteFormValidator.formatDisplayLocation(quote.location)
    }

    private var personalNote: String? {
        QuoteFormValidator.normalizedOptionalField(quote.note)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let metadataLineLimit: Int? = dynamicTypeSize.isAccessibilitySize ? nil : 1

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "quote.opening")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Spacer()

                Menu {
                    Button("Open quote", systemImage: "arrow.up.left.and.arrow.down.right", action: onOpen)
                    Button("Edit quote", systemImage: "pencil", action: onEdit)
                    Button("Copy quote", systemImage: "doc.on.doc", action: onCopy)
                    Divider()
                    Button("Delete quote", systemImage: "trash", role: .destructive, action: onDelete)
                } label: {
                    Label("Quote options", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
            }

            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(formattedQuote)
                        .font(.system(.title3, design: .serif).italic())
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let personalNote {
                        Divider()
                            .overlay(palette.border)

                        Text(personalNote)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "book")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityHidden(true)

                        Text(displayLocation.map { "\(bookTitle) · \($0)" } ?? bookTitle)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(metadataLineLimit)
                            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens full quote details")
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .editorialCard(cornerRadius: 16)
    }
}
