import ReflectionReadCore
import SwiftData
import SwiftUI

struct MyAnswersSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext

    @Query private var answers: [LocalReflectAnswer]

    let bookTitle: String
    let highlightedAnswerID: String?
    let syncCoordinator: AppSyncCoordinator?

    @State private var answerPendingDeletion: LocalReflectAnswer?
    @State private var errorMessage: String?

    init(
        bookID: String,
        bookTitle: String,
        highlightedAnswerID: String? = nil,
        syncCoordinator: AppSyncCoordinator?
    ) {
        self.bookTitle = bookTitle
        self.highlightedAnswerID = highlightedAnswerID
        self.syncCoordinator = syncCoordinator
        _answers = Query(
            filter: #Predicate<LocalReflectAnswer> { $0.userBookID == bookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalReflectAnswer.answeredAt, order: .reverse)]
        )
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 14) {
            BookDetailSheetHeaderView(
                title: "My answers",
                systemImage: "clock.arrow.circlepath",
                bookTitle: bookTitle,
                onClose: { dismiss() }
            )

            if let errorMessage {
                InlineErrorBannerView(
                    message: errorMessage,
                    style: .error,
                    onDismiss: { self.errorMessage = nil }
                )
            }

            if answers.isEmpty {
                ContentUnavailableView(
                    "No saved answers yet",
                    systemImage: "text.bubble",
                    description: Text("Use Reflect with me to answer a question about this book.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(answers) { answer in
                                MyAnswerRowView(
                                    question: answer.question,
                                    answer: answer.answer,
                                    answeredAt: answer.answeredAt,
                                    isHighlighted: answer.id == highlightedAnswerID,
                                    isReadOnly: isReadOnly,
                                    onDelete: { answerPendingDeletion = answer }
                                )
                                .id(answer.id)
                            }
                        }
                        .padding(.bottom, 16)
                    }
                    .scrollIndicators(.hidden)
                    .task(id: highlightedAnswerID) {
                        guard let targetID = highlightedAnswerID,
                            answers.contains(where: { $0.id == targetID })
                        else {
                            return
                        }
                        if reduceMotion {
                            proxy.scrollTo(targetID, anchor: .top)
                        } else {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(targetID, anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .confirmationDialog(
            "Delete answer?",
            item: $answerPendingDeletion,
            titleVisibility: .visible
        ) { answer in
            Button("Delete answer", role: .destructive) {
                Task {
                    await deleteAnswer(answer)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the saved question and answer from your library.")
        }
    }

    private func deleteAnswer(_ answer: LocalReflectAnswer) async {
        guard !isReadOnly else { return }
        errorMessage = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteReflectAnswer(answerID: answer.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                errorMessage = AppErrorMapper.message(for: error, context: .deleteReflectAnswer)
            }
        } else {
            let previousDeletedAt = answer.deletedAt
            let previousUpdatedAt = answer.updatedAt
            let now = Date.now
            answer.deletedAt = now
            answer.updatedAt = now
            do {
                try modelContext.save()
            } catch {
                answer.deletedAt = previousDeletedAt
                answer.updatedAt = previousUpdatedAt
                errorMessage = AppErrorMapper.message(for: error, context: .deleteReflectAnswer)
            }
        }
    }
}
