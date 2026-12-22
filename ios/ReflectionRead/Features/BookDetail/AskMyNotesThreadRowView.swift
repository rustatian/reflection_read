import SwiftUI

struct AskMyNotesThreadRowView: View {
    let summary: AskMyNotesThreadSummary
    let calendar: Calendar
    let dynamicTypeSize: DynamicTypeSize
    let palette: AppPalette

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 34, height: 34)
                .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: summary.title)
                    .font(AppTypography.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if !summary.lastPreview.isEmpty {
                    Text(verbatim: summary.lastPreview)
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        messageCountText
                        dateText
                    }
                } else {
                    HStack(spacing: 6) {
                        messageCountText
                        Text(verbatim: "·")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityHidden(true)
                        dateText
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .accessibilityHidden(true)
        }
        .padding(14)
        .frame(minHeight: 56)
        .editorialCard(cornerRadius: 16)
        .contentShape(.rect)
        .accessibilityHint("Opens this chat")
    }

    private var messageCountText: some View {
        Text("^[\(summary.messageCount) message](inflect: true)", comment: "Message count label on a saved chat row.")
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
    }

    @ViewBuilder
    private var dateText: some View {
        switch summary.updatedAt.readerDayDivider(calendar: calendar) {
        case .today:
            Text(summary.updatedAt, format: .dateTime.hour().minute())
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        case .yesterday:
            Text("Yesterday", comment: "Relative date label for a chat updated yesterday.")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        case let .date(value):
            Text(value, format: .dateTime.month(.abbreviated).day().year())
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        }
    }
}
