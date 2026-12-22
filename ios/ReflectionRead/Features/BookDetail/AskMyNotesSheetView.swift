import ReflectionReadCore
import SwiftData
import SwiftUI

struct AskMyNotesSheetView: View {
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    @Query private var persistedThreads: [LocalAskNoteThread]
    @Query private var persistedMessages: [LocalAskNoteMessage]

    let userBookID: String
    let bookTitle: String
    let notes: [LocalNote]
    let hasAIConsent: Bool
    let onAsk:
        @MainActor (
            _ threadID: String,
            _ adoptLegacyMessages: Bool,
            _ question: String,
            _ questionMessageID: String,
            _ questionCreatedAt: Date,
            _ history: [StatelessChatTurnInput]
        ) async throws(APIError) -> SavedAskBookNotesExchange
    let onRenameThread: @MainActor (_ threadID: String?, _ title: String) async throws(APIError) -> String
    let onDeleteThread: @MainActor (_ threadID: String?) async throws(APIError) -> Void
    let onSelectNote: (String) -> Void
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var navigationPath: [AskMyNotesThreadTarget] = []
    @State private var hasInitializedRoute = false
    @State private var isMutatingThread = false
    @State private var listErrorMessage: String?
    @State private var renameRequest: AskMyNotesRenameRequest?
    @State private var deleteTarget: AskMyNotesThreadTarget?

    init(
        userBookID: String,
        bookTitle: String,
        notes: [LocalNote],
        hasAIConsent: Bool,
        onAsk:
            @escaping @MainActor (
                _ threadID: String,
                _ adoptLegacyMessages: Bool,
                _ question: String,
                _ questionMessageID: String,
                _ questionCreatedAt: Date,
                _ history: [StatelessChatTurnInput]
            ) async throws(APIError) -> SavedAskBookNotesExchange,
        onRenameThread: @escaping @MainActor (_ threadID: String?, _ title: String) async throws(APIError) -> String,
        onDeleteThread: @escaping @MainActor (_ threadID: String?) async throws(APIError) -> Void,
        onSelectNote: @escaping (String) -> Void,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void
    ) {
        self.userBookID = userBookID
        self.bookTitle = bookTitle
        self.notes = notes
        self.hasAIConsent = hasAIConsent
        self.onAsk = onAsk
        self.onRenameThread = onRenameThread
        self.onDeleteThread = onDeleteThread
        self.onSelectNote = onSelectNote
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro

        let targetBookID = userBookID
        _persistedThreads = Query(
            filter: #Predicate<LocalAskNoteThread> { $0.userBookID == targetBookID },
            sort: [
                SortDescriptor(\LocalAskNoteThread.updatedAt, order: .reverse),
                SortDescriptor(\LocalAskNoteThread.id, order: .reverse),
            ]
        )
        _persistedMessages = Query(
            filter: #Predicate<LocalAskNoteMessage> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [
                SortDescriptor(\LocalAskNoteMessage.createdAt, order: .forward),
                SortDescriptor(\LocalAskNoteMessage.id, order: .forward),
            ]
        )
    }

    private var notesWithTextCount: Int {
        notes.count(where: \.hasContent)
    }

    private var threadSummaries: [AskMyNotesThreadSummary] {
        AskMyNotesThreadListBuilder.build(threads: persistedThreads, messages: persistedMessages)
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let summaries = threadSummaries

        NavigationStack(path: $navigationPath) {
            chatListContent(summaries: summaries, palette: palette)
                .navigationTitle("Ask My Notes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !isReadOnly {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("New chat", systemImage: "square.and.pencil") {
                                startNewChat(replaceTop: false)
                            }
                            .disabled(isMutatingThread)
                        }
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
                .navigationDestination(for: AskMyNotesThreadTarget.self) { target in
                    AskMyNotesConversationView(
                        userBookID: userBookID,
                        bookTitle: bookTitle,
                        initialTarget: target,
                        threadSummaries: summaries,
                        persistedThreads: persistedThreads,
                        persistedMessages: persistedMessages,
                        notes: notes,
                        hasAIConsent: hasAIConsent,
                        onAsk: onAsk,
                        onRenameThread: onRenameThread,
                        onDeleteThread: onDeleteThread,
                        onStartNewChat: {
                            startNewChat(replaceTop: true)
                        },
                        onDidDeleteThread: { deletedTarget in
                            let currentSummaries = AskMyNotesThreadListBuilder.build(
                                threads: persistedThreads,
                                messages: persistedMessages
                            )
                            if currentSummaries.contains(where: { $0.target != deletedTarget }) {
                                navigationPath.removeAll()
                            } else {
                                dismiss()
                            }
                        },
                        onSelectNote: onSelectNote,
                        onRequestAIConsent: onRequestAIConsent,
                        onUpgradeToPro: onUpgradeToPro,
                        onDismissSheet: { dismiss() }
                    )
                    .id(target)
                }
        }
        .onAppear {
            guard !hasInitializedRoute else { return }
            hasInitializedRoute = true
            if summaries.isEmpty && !isReadOnly {
                navigationPath = [.thread(id: UUIDv7.generate())]
            }
        }
        .askMyNotesRenameAlert(item: $renameRequest) { target, rawTitle in
            performRename(target: target, rawTitle: rawTitle)
        }
        .askMyNotesDeleteDialog(item: $deleteTarget) { target in
            performDelete(target)
        }
    }

    @ViewBuilder
    private func chatListContent(summaries: [AskMyNotesThreadSummary], palette: AppPalette) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                AskMyNotesScopeCardView(
                    bookTitle: bookTitle,
                    scopeDescription: scopeDescription,
                    palette: palette
                )

                if let listErrorMessage {
                    InlineErrorBannerView(
                        message: listErrorMessage,
                        style: .error,
                        onDismiss: { self.listErrorMessage = nil }
                    )
                }

                if !isReadOnly {
                    Button {
                        startNewChat(replaceTop: false)
                    } label: {
                        Label("New chat", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isMutatingThread)
                }

                if summaries.isEmpty {
                    emptyListCard(palette: palette)
                        .padding(.top, 4)
                } else {
                    Text("Saved chats (\(summaries.count))")
                        .font(AppTypography.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.top, 6)

                    ForEach(summaries) { summary in
                        Button {
                            guard navigationPath.isEmpty else { return }
                            navigationPath.append(summary.target)
                        } label: {
                            AskMyNotesThreadRowView(
                                summary: summary,
                                calendar: calendar,
                                dynamicTypeSize: dynamicTypeSize,
                                palette: palette
                            )
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !isReadOnly {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    deleteTarget = summary.target
                                }
                                .disabled(isMutatingThread)

                                Button("Rename", systemImage: "pencil") {
                                    renameRequest = AskMyNotesRenameRequest(
                                        target: summary.target,
                                        initialTitle: summary.title
                                    )
                                }
                                .tint(
                                    colorScheme == .dark
                                        ? AppPalette.light.buttonBackground
                                        : palette.buttonBackground
                                )
                                .disabled(isMutatingThread)
                            }
                        }
                        .contextMenu {
                            if !isReadOnly {
                                Button("Rename chat", systemImage: "pencil") {
                                    renameRequest = AskMyNotesRenameRequest(
                                        target: summary.target,
                                        initialTitle: summary.title
                                    )
                                }
                                .disabled(isMutatingThread)

                                Button("Delete chat", systemImage: "trash", role: .destructive) {
                                    deleteTarget = summary.target
                                }
                                .disabled(isMutatingThread)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .swipeActionsContainer()
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
    }

    private var scopeDescription: LocalizedStringKey {
        "Chats stay scoped to ^[\(notesWithTextCount) saved note](inflect: true) in this book."
    }

    private func emptyListCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(isReadOnly ? "No saved chats for this book" : "Start a new chat")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Text(
                isReadOnly
                    ? "Connect and sync your library to create new chats."
                    : "Tap New chat above to ask questions about this book's notes."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    private func startNewChat(replaceTop: Bool) {
        if !replaceTop {
            guard navigationPath.isEmpty else { return }
        }
        let nextTarget = AskMyNotesThreadTarget.thread(id: UUIDv7.generate())
        if replaceTop {
            navigationPath = [nextTarget]
        } else {
            navigationPath.append(nextTarget)
        }
    }

    private func performRename(target: AskMyNotesThreadTarget, rawTitle: String) {
        guard !isMutatingThread else { return }
        let cleanTitle: String
        switch AskMyNotesThreadTitle.validate(rawTitle) {
        case let .success(validated):
            cleanTitle = validated
        case let .failure(validationError):
            listErrorMessage = validationError.localizedDescription
            return
        }

        isMutatingThread = true
        listErrorMessage = nil
        Task {
            defer { isMutatingThread = false }
            do {
                _ = try await onRenameThread(target.threadID, cleanTitle)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                listErrorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }

    private func performDelete(_ target: AskMyNotesThreadTarget) {
        guard !isMutatingThread else { return }
        isMutatingThread = true
        listErrorMessage = nil
        Task {
            defer { isMutatingThread = false }
            do {
                try await onDeleteThread(target.threadID)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                listErrorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }
}
