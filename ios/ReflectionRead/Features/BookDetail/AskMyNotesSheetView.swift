import ReflectionReadCore
import SwiftData
import SwiftUI

struct AskMyNotesSheetView: View {
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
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
    @State private var threadPendingRename: AskMyNotesThreadSummary?
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var threadPendingDeletion: AskMyNotesThreadSummary?
    @State private var showDeleteDialog = false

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

    private var mappedMessages: [AskMyNotesMessage] {
        persistedMessages.map(AskMyNotesMessage.init(localMessage:))
    }

    private var threadSummaries: [AskMyNotesThreadSummary] {
        AskMyNotesThreadListBuilder.build(threads: persistedThreads, messages: persistedMessages)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let summaries = threadSummaries
        let allMessages = mappedMessages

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
                        allBookMessages: allMessages,
                        notes: notes,
                        hasAIConsent: hasAIConsent,
                        onAsk: onAsk,
                        onRenameThread: onRenameThread,
                        onDeleteThread: onDeleteThread,
                        onStartNewChat: {
                            startNewChat(replaceTop: true)
                        },
                        onDidDeleteThread: { deletedTarget in
                            let hasRemaining = summaries.contains { $0.target != deletedTarget }
                            if hasRemaining {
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
                }
        }
        .onAppear {
            guard !hasInitializedRoute else { return }
            hasInitializedRoute = true
            if summaries.isEmpty && !isReadOnly {
                navigationPath = [.thread(id: UUIDv7.generate())]
            }
        }
        .askMyNotesRenameAlert(
            isPresented: $showRenameAlert,
            draftTitle: $renameDraft,
            onSave: { rawTitle in
                guard let target = threadPendingRename?.target else { return }
                threadPendingRename = nil
                performRename(target: target, rawTitle: rawTitle)
            },
            onCancel: {
                threadPendingRename = nil
            }
        )
        .askMyNotesDeleteDialog(
            isPresented: $showDeleteDialog,
            onConfirm: {
                guard let summary = threadPendingDeletion else { return }
                threadPendingDeletion = nil
                performDelete(summary)
            },
            onCancel: {
                threadPendingDeletion = nil
            }
        )
    }

    @ViewBuilder
    private func chatListContent(summaries: [AskMyNotesThreadSummary], palette: AppPalette) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    bookScopeCard(palette: palette)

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
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 18, bottom: 8, trailing: 18))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            if summaries.isEmpty {
                Section {
                    emptyListCard(palette: palette)
                        .listRowInsets(EdgeInsets(top: 8, leading: 18, bottom: 16, trailing: 18))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(summaries) { summary in
                        Button {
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
                        .listRowInsets(EdgeInsets(top: 6, leading: 18, bottom: 6, trailing: 18))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !isReadOnly {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    threadPendingDeletion = summary
                                    showDeleteDialog = true
                                }
                                .disabled(isMutatingThread)

                                Button("Rename", systemImage: "pencil") {
                                    beginRename(summary)
                                }
                                .tint(palette.accent)
                                .disabled(isMutatingThread)
                            }
                        }
                        .contextMenu {
                            if !isReadOnly {
                                Button("Rename chat", systemImage: "pencil") {
                                    beginRename(summary)
                                }
                                .disabled(isMutatingThread)

                                Button("Delete chat", systemImage: "trash", role: .destructive) {
                                    threadPendingDeletion = summary
                                    showDeleteDialog = true
                                }
                                .disabled(isMutatingThread)
                            }
                        }
                    }
                } header: {
                    Text("Saved chats (\(summaries.count))")
                        .font(AppTypography.footnote.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
    }

    private func bookScopeCard(palette: AppPalette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 30, height: 30)
                .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(bookTitle)
                    .font(AppTypography.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(scopeDescription)
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    private var scopeDescription: LocalizedStringKey {
        if notesWithTextCount == 1 {
            "Chats stay scoped to 1 saved note in this book."
        } else {
            "Chats stay scoped to \(notesWithTextCount) saved notes in this book."
        }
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
        let nextTarget = AskMyNotesThreadTarget.thread(id: UUIDv7.generate())
        if replaceTop {
            navigationPath = [nextTarget]
        } else {
            navigationPath.append(nextTarget)
        }
    }

    private func beginRename(_ summary: AskMyNotesThreadSummary) {
        threadPendingRename = summary
        renameDraft = summary.title
        showRenameAlert = true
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

    private func performDelete(_ summary: AskMyNotesThreadSummary) {
        guard !isMutatingThread else { return }
        isMutatingThread = true
        listErrorMessage = nil
        Task {
            defer { isMutatingThread = false }
            do {
                try await onDeleteThread(summary.target.threadID)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                listErrorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }
}

private struct AskMyNotesThreadRowView: View {
    let summary: AskMyNotesThreadSummary
    let calendar: Calendar
    let dynamicTypeSize: DynamicTypeSize
    let palette: AppPalette

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 34, height: 34)
                .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(summary.title)
                    .font(AppTypography.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)

                if !summary.lastPreview.isEmpty {
                    Text(summary.lastPreview)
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
                        Text("·")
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
        Group {
            if summary.messageCount == 1 {
                Text("1 message", comment: "Single message count label on a saved chat row.")
            } else {
                Text("\(summary.messageCount) messages", comment: "Message count label on a saved chat row.")
            }
        }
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

private struct AskMyNotesRenameAlertModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var draftTitle: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    func body(content: Content) -> some View {
        content.alert("Rename Chat", isPresented: $isPresented) {
            TextField("Chat title", text: $draftTitle)
                .textInputAutocapitalization(.sentences)
            Button("Save") {
                onSave(draftTitle)
            }
            Button("Cancel", role: .cancel, action: onCancel)
        } message: {
            Text("Enter a title for this chat.")
        }
    }
}

private struct AskMyNotesDeleteDialogModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete Chat?",
            isPresented: $isPresented,
            titleVisibility: .visible
        ) {
            Button("Delete chat", role: .destructive, action: onConfirm)
            Button("Cancel", role: .cancel, action: onCancel)
        } message: {
            Text("This removes this saved chat for this book. Your notes stay unchanged.")
        }
    }
}

extension View {
    func askMyNotesRenameAlert(
        isPresented: Binding<Bool>,
        draftTitle: Binding<String>,
        onSave: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        modifier(
            AskMyNotesRenameAlertModifier(
                isPresented: isPresented,
                draftTitle: draftTitle,
                onSave: onSave,
                onCancel: onCancel
            )
        )
    }

    func askMyNotesDeleteDialog(
        isPresented: Binding<Bool>,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        modifier(
            AskMyNotesDeleteDialogModifier(
                isPresented: isPresented,
                onConfirm: onConfirm,
                onCancel: onCancel
            )
        )
    }
}
