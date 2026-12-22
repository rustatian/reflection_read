import ReflectionReadCore
import SwiftUI

struct AskMyNotesDayDividerView: View {
    @Environment(\.calendar) private var calendar

    let date: Date
    let palette: AppPalette

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            labelView
                .font(AppTypography.chip)
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(palette.surfaceSecondary, in: Capsule())
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var labelView: some View {
        switch date.readerDayDivider(calendar: calendar) {
        case .today:
            Text("Today", comment: "Day divider label for messages sent today.")
        case .yesterday:
            Text("Yesterday", comment: "Day divider label for messages sent yesterday.")
        case let .date(value):
            Text(value, format: .dateTime.month(.abbreviated).day().year())
        }
    }
}

struct AskMyNotesUserMessageView: View {
    let text: String
    let createdAt: Date
    let palette: AppPalette

    var body: some View {
        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 4) {
                Text(text)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.onAccent)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(palette.buttonBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text(createdAt, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(palette.textSecondary)
                    .padding(.trailing, 4)
            }
        }
    }
}

struct AskMyNotesAssistantCardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let message: AskMyNotesMessage
    let notesByID: [String: LocalNote]
    let palette: AppPalette
    let onSelectNote: (String) -> Void

    var body: some View {
        let resolvedRelatedNotes = message.relatedNoteIDs.compactMap { notesByID[$0] }
        let badgeForeground = message.insufficientNotes ? palette.reflectionAhaIcon : palette.aiBadgeForeground
        let badgeBackground = message.insufficientNotes ? palette.reflectionAha : palette.aiBadgeBackground
        let badge = HStack(spacing: 6) {
            Image(systemName: message.insufficientNotes ? "info.circle" : "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(badgeForeground)
                .accessibilityHidden(true)

            Text(message.insufficientNotes ? "Not enough info in your notes" : "Grounded in your notes")
                .font(AppTypography.chip)
                .foregroundStyle(badgeForeground)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(badgeBackground, in: Capsule())
        let timeLabel = Text(message.createdAt, format: .dateTime.hour().minute())
            .font(.caption)
            .foregroundStyle(palette.textSecondary)

        VStack(alignment: .leading, spacing: 14) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    badge
                    timeLabel
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        badge
                            .fixedSize()
                        Spacer(minLength: 6)
                        timeLabel
                            .lineLimit(1)
                            .fixedSize()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        badge
                        timeLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("AI interpretation")
                    .font(AppTypography.footnote.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)

                Text(message.text)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !message.directQuotes.isEmpty {
                Divider()
                    .overlay(palette.border)

                VStack(alignment: .leading, spacing: 10) {
                    Text("From your notes")
                        .font(AppTypography.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)

                    ForEach(message.directQuotes.enumerated(), id: \.offset) { _, quote in
                        quoteExcerptRow(quote)
                    }
                }
            }

            if !resolvedRelatedNotes.isEmpty {
                Divider()
                    .overlay(palette.border)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Related notes")
                        .font(AppTypography.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)

                    ForEach(resolvedRelatedNotes, id: \.id) { note in
                        relatedNoteRow(note)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func quoteExcerptRow(_ quote: AskBookNotesQuote) -> some View {
        let sourceNote = notesByID[quote.noteID]

        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(palette.accentText)
                .frame(width: 3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(QuoteFormValidator.formatDisplayQuote(quote.quote))
                    .font(.system(.subheadline, design: .serif).italic())
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                if let sourceNote {
                    Text(sourceNote.createdAt.readerTimestamp)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func relatedNoteRow(_ note: LocalNote) -> some View {
        let timestamp = note.createdAt.readerTimestamp
        let previewText = note.trimmedSummary ?? note.trimmedContent

        return Button {
            onSelectNote(note.id)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: note.kind == .voice ? "waveform.badge.mic" : "doc.text")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                    .frame(width: 28, height: 28)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(timestamp)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)

                    if !previewText.isEmpty {
                        Text(previewText)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Closes chat and jumps to this note")
    }
}
