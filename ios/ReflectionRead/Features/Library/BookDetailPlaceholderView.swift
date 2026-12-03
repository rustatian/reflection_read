import ReflectionReadCore
import SwiftUI

struct BookDetailPlaceholderView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let book: LocalBook
    let onUpdateProgress: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Button("Back", systemImage: "arrow.left") {
                    dismiss()
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)

                HStack(alignment: .top, spacing: 16) {
                    BookCoverView(
                        title: book.title,
                        author: book.author,
                        localPath: book.customCoverLocalPath,
                        remoteURL: book.coverURL,
                        width: 84,
                        height: 122,
                        cornerRadius: 10
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Text(book.title)
                            .font(AppTypography.sectionTitle)
                            .foregroundStyle(palette.textPrimary)

                        Text(book.author)
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)

                        if !book.skillNames.isEmpty {
                            FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                ForEach(book.skillNames, id: \.self) { skill in
                                    SkillChipView(title: skill)
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    BookProgressBarView(percent: book.progressPercent, isCompleted: book.status == .read)

                    Button("Update reading progress", action: onUpdateProgress)
                        .buttonStyle(SecondaryButtonStyle())
                }
                .padding(16)
                .editorialCard(cornerRadius: 18)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Notes & Reflection")
                        .font(AppTypography.cardTitle)
                        .foregroundStyle(palette.textPrimary)

                    Text("Text thoughts, voice recordings, and AI book reflections for this book arrive in the next milestone.")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .editorialCard(cornerRadius: 18)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .toolbarVisibility(.hidden, for: .navigationBar)
    }
}
