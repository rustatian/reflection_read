import SwiftUI

struct ActionPossibilitiesSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    @Bindable var session: ActionPossibilitiesSession
    let hasAIConsent: Bool
    let onSelectIdea: (String) -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 16) {
            BookDetailSheetHeaderView(
                title: "Show me some possibilities",
                systemImage: "sparkles",
                bookTitle: session.bookTitle,
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch session.loadState {
                    case .loading:
                        HStack(spacing: 12) {
                            ProgressView()
                                .tint(palette.accentText)
                            Text("Finding a few practical ideas from your notes...")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .padding(.top, 12)

                    case .insufficientNotes:
                        ContentUnavailableView(
                            "Need a bit more material",
                            systemImage: "note.text",
                            description: Text("Add another note or answer, or write your own action item.")
                        )

                    case let .failed(message):
                        InlineErrorBannerView(
                            message: message,
                            style: .error,
                            retryTitle: isReadOnly ? nil : "Try again",
                            onRetry: isReadOnly
                                ? nil
                                : { session.retryLoad(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly) }
                        )

                    case let .ready(options):
                        Text("Choose an idea to edit before you save it.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)

                        ForEach(options, id: \.self) { option in
                            Button {
                                guard !isReadOnly else { return }
                                onSelectIdea(option)
                            } label: {
                                HStack(alignment: .center, spacing: 12) {
                                    Text(option)
                                        .font(AppTypography.subheadline)
                                        .foregroundStyle(palette.textPrimary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textSecondary)
                                        .accessibilityHidden(true)
                                }
                                .padding(14)
                                .frame(minHeight: 44, alignment: .leading)
                                .editorialCard(cornerRadius: 14, background: palette.surfaceSecondary)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .disabled(isReadOnly)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)

            Button {
                dismiss()
            } label: {
                Text("Not now")
                    .font(.system(.subheadline, design: .default, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: session.loadTrigger) {
            await session.loadOptionsIfNeeded(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
        }
    }
}
