import ReflectionReadCore
import SwiftUI
import UIKit

struct QuoteDetailSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let quote: LocalQuote
    let bookTitle: String
    let bookAuthor: String
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var copyFeedbackToken = 0
    @State private var didCopyQuote = false

    private var formattedQuote: String {
        QuoteFormValidator.formatDisplayQuote(quote.text)
    }

    private var displayLocation: String? {
        QuoteFormValidator.formatDisplayLocation(quote.location)
    }

    private var personalNote: String? {
        QuoteFormValidator.normalizedOptionalField(quote.note)
    }

    private var formattedTimestamp: String {
        let datePart = quote.createdAt.formatted(.dateTime.month(.abbreviated).day().year())
        let timePart = quote.createdAt.formatted(.dateTime.hour().minute())
        return "\(datePart) · \(timePart)"
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "quote.opening")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)

                            Spacer()

                            Text(formattedTimestamp)
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                        }

                        Text(formattedQuote)
                            .font(.system(.title3, design: .serif).italic())
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        Divider()
                            .overlay(palette.border)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(bookTitle)
                                .font(AppTypography.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)

                            Text(displayLocation.map { "\(bookAuthor) · \($0)" } ?? bookAuthor)
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 18)

                    if let personalNote {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Personal note", systemImage: "note.text")
                                .font(AppTypography.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)

                            Text(personalNote)
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .editorialCard(cornerRadius: 16)
                    }

                    VStack(spacing: 10) {
                        Button(action: copyQuote) {
                            Label(didCopyQuote ? "Copied" : "Copy quote", systemImage: didCopyQuote ? "checkmark" : "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle())

                        Button(action: triggerEdit) {
                            Label("Edit quote", systemImage: "pencil")
                                .font(AppTypography.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 46)
                                .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive, action: triggerDelete) {
                            Label("Delete quote", systemImage: "trash")
                                .font(AppTypography.subheadline.weight(.semibold))
                                .foregroundStyle(palette.destructive)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 46)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Saved quote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .task(id: copyFeedbackToken) {
                guard copyFeedbackToken > 0 else { return }
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled {
                    didCopyQuote = false
                }
            }
        }
    }

    private func copyQuote() {
        UIPasteboard.general.string = quote.text.trimmingCharacters(in: .whitespacesAndNewlines)
        didCopyQuote = true
        copyFeedbackToken += 1
    }

    private func triggerEdit() {
        onEdit()
        dismiss()
    }

    private func triggerDelete() {
        onDelete()
        dismiss()
    }
}
