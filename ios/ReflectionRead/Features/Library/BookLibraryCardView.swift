import ReflectionReadCore
import SwiftUI

struct BookLibraryCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    let book: LocalBook
    var resolveEncryptedCover: (@MainActor () async -> String?)? = nil
    let onOpenBook: () -> Void
    let onUpdateProgress: () -> Void
    let onToggleStatus: () -> Void
    let onDelete: () -> Void

    private var metadataLine: String? {
        var parts: [String] = []
        if let pageCount = book.pageCount, pageCount > 0 {
            parts.append("\(pageCount) pages")
        }
        if let year = book.publishedYear {
            parts.append(String(year))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Button(action: onOpenBook) {
                    HStack(alignment: .top, spacing: 14) {
                        BookCoverView(
                            title: book.title,
                            author: book.author,
                            localPath: book.customCoverLocalPath,
                            remoteURL: book.coverURL,
                            encryptedBlobID: book.customCoverBlobID,
                            resolveEncryptedCover: resolveEncryptedCover,
                            width: 78,
                            height: 114,
                            cornerRadius: 10
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(book.title)
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            Text(book.author)
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)

                            if let metadataLine {
                                Text(metadataLine)
                                    .font(AppTypography.footnote)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                    .padding(.top, 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(book.title) by \(book.author)")

                Menu {
                    Button("Update progress", systemImage: "slider.horizontal.3", action: onUpdateProgress)

                    if book.status == .read {
                        Button("Mark as reading", systemImage: "book", action: onToggleStatus)
                    } else {
                        Button("Mark as read", systemImage: "checkmark.circle", action: onToggleStatus)
                    }

                    Divider()

                    Button("Delete book", systemImage: "trash", role: .destructive, action: onDelete)
                } label: {
                    Label("Book options for \(book.title)", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
            }

            Button(action: onUpdateProgress) {
                BookProgressBarView(percent: book.progressPercent, isCompleted: book.status == .read)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reading progress \(book.progressPercent) percent. Tap to update.")

            if !book.skillNames.isEmpty {
                FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(book.skillNames, id: \.self) { skill in
                        SkillChipView(title: skill)
                    }
                }
            }
        }
        .padding(14)
        .editorialCard(cornerRadius: 20)
    }
}

struct BookProgressBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    let percent: Int
    var isCompleted: Bool = false

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let clamped = min(100, max(0, percent))

        HStack(spacing: 10) {
            ProgressFillLayout(fraction: Double(clamped) / 100.0) {
                Capsule()
                    .fill(palette.surfaceSecondary)

                Capsule()
                    .fill(palette.accentGradient)
            }
            .frame(height: 6)

            if isCompleted && clamped == 100 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.accent)
                    .accessibilityLabel("Completed, 100 percent")
            } else {
                Text("\(clamped)%")
                    .font(.system(.caption, design: .default, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
            }
        }
    }
}

private struct ProgressFillLayout: Layout {
    let fraction: Double

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        CGSize(width: proposal.width ?? 120, height: proposal.height ?? 6)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count >= 2 else { return }
        subviews[0].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )

        let clampedFraction = min(1, max(0, fraction))
        let fillWidth: CGFloat = clampedFraction > 0
            ? max(bounds.height, bounds.width * clampedFraction)
            : 0
        subviews[1].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: fillWidth, height: bounds.height)
        )
    }
}
