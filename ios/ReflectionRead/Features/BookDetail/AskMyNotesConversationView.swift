import ReflectionReadCore
import SwiftUI

struct AskMyNotesConversationView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    let userBookID: String
    let bookTitle: String
    let threadSummaries: [AskMyNotesThreadSummary]
    let persistedThreads: [LocalAskNoteThread]
    let persistedMessages: [LocalAskNoteMessage]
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
    let onStartNewChat: () -> Void
    let onDidDeleteThread: (_ deletedTarget: AskMyNotesThreadTarget) -> Void
    let onSelectNote: (String) -> Void
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void
    let onDismissSheet: () -> Void

    @State private var currentTarget: AskMyNotesThreadTarget
    @State private var isAsking = false
    @State private var isMutatingThread = false
    @State private var renameRequest: AskMyNotesRenameRequest?
    @State private var deleteTarget: AskMyNotesThreadTarget?
    @State private var errorMessage: String?
    @State private var canRetryLastQuestion = false
    @State private var lastAttemptedQuestion: String?
    @State private var lastAttemptedQuestionID: String?
    @State private var lastAttemptedQuestionCreatedAt: Date?
    @State private var lastAttemptedHistory: [StatelessChatTurnInput] = []
    @State private var pendingUserMessage: AskMyNotesMessage?
    @State private var optimisticSavedMessages: [AskMyNotesMessage] = []
    @State private var askTask: Task<Void, Never>?
    @State private var hasPerformedInitialScroll = false
    @FocusState private var isInputFocused: Bool

    private static let loadingRowID = "ask-my-notes-loading"

    init(
        userBookID: String,
        bookTitle: String,
        initialTarget: AskMyNotesThreadTarget,
        threadSummaries: [AskMyNotesThreadSummary],
        persistedThreads: [LocalAskNoteThread],
        persistedMessages: [LocalAskNoteMessage],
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
        onStartNewChat: @escaping () -> Void,
        onDidDeleteThread: @escaping (_ deletedTarget: AskMyNotesThreadTarget) -> Void,
        onSelectNote: @escaping (String) -> Void,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void,
        onDismissSheet: @escaping () -> Void
    ) {
        self.userBookID = userBookID
        self.bookTitle = bookTitle
        self.threadSummaries = threadSummaries
        self.persistedThreads = persistedThreads
        self.persistedMessages = persistedMessages
        self.notes = notes
        self.hasAIConsent = hasAIConsent
        self.onAsk = onAsk
        self.onRenameThread = onRenameThread
        self.onDeleteThread = onDeleteThread
        self.onStartNewChat = onStartNewChat
        self.onDidDeleteThread = onDidDeleteThread
        self.onSelectNote = onSelectNote
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        self.onDismissSheet = onDismissSheet
        _currentTarget = State(initialValue: initialTarget)
    }

    private var notesWithTextCount: Int {
        notes.count(where: \.hasContent)
    }

    private var activeSummary: AskMyNotesThreadSummary? {
        threadSummaries.first { $0.target == currentTarget }
    }

    private var showBackToList: Bool {
        !threadSummaries.isEmpty
    }

    private func persistedThreadMessages() -> [AskMyNotesMessage] {
        AskMyNotesThreadListBuilder.messages(
            for: currentTarget,
            threads: persistedThreads,
            messages: persistedMessages
        )
    }

    private func committedMessages(from savedMessages: [AskMyNotesMessage]) -> [AskMyNotesMessage] {
        let savedIDs = Set(savedMessages.map(\.id))
        let pendingCommit = optimisticSavedMessages.filter { !savedIDs.contains($0.id) }
        return savedMessages + pendingCommit
    }

    private func displayedMessages(from committed: [AskMyNotesMessage]) -> [AskMyNotesMessage] {
        guard let pendingUserMessage, !committed.contains(where: { $0.id == pendingUserMessage.id }) else {
            return committed
        }
        return committed + [pendingUserMessage]
    }

    private func navigationTitle(for active: AskMyNotesThreadSummary?) -> Text {
        if let active {
            return Text(verbatim: active.title)
        }
        return Text("New chat", comment: "Navigation title for an unsaved Ask My Notes chat.")
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let notesByID = Dictionary(
            notes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let savedMessages = persistedThreadMessages()
        let committed = committedMessages(from: savedMessages)
        let messages = displayedMessages(from: committed)
        let active = activeSummary
        let hasSavedContent = !committed.isEmpty || active != nil
        let dayStartIDs = Self.dayStartMessageIDs(for: messages, calendar: calendar)

        VStack(spacing: 0) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        AskMyNotesScopeCardView(
                            bookTitle: bookTitle,
                            scopeDescription: scopeDescription,
                            palette: palette
                        )

                        if !isReadOnly {
                            if !hasAIConsent {
                                cloudAIDisabledCard(palette: palette)
                            } else if notesWithTextCount == 0 {
                                noNotesCard(palette: palette)
                            } else if messages.isEmpty && !isAsking {
                                starterPromptsCard(palette: palette)
                            }
                        }

                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 10) {
                                if dayStartIDs.contains(message.id) {
                                    AskMyNotesDayDividerView(date: message.createdAt, palette: palette)
                                }
                                if message.role == .user {
                                    AskMyNotesUserMessageView(
                                        text: message.text,
                                        createdAt: message.createdAt,
                                        palette: palette
                                    )
                                } else {
                                    AskMyNotesAssistantCardView(
                                        message: message,
                                        notesByID: notesByID,
                                        palette: palette,
                                        onSelectNote: { noteID in
                                            onSelectNote(noteID)
                                            onDismissSheet()
                                        }
                                    )
                                }
                            }
                            .id(message.id)
                        }

                        if isAsking {
                            loadingCard(palette: palette)
                                .id(Self.loadingRowID)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .task(id: savedMessages.isEmpty) {
                    guard !hasPerformedInitialScroll, let lastID = messages.last?.id else { return }
                    hasPerformedInitialScroll = true
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    scrollProxy.scrollTo(lastID, anchor: .bottom)
                }
                .onChange(of: messages.count) { _, _ in
                    scrollToLatest(messages: messages, using: scrollProxy)
                }
                .onChange(of: isAsking) { _, asking in
                    if asking {
                        scrollToLatest(messages: messages, using: scrollProxy)
                    }
                }
            }

            if !isReadOnly {
                Divider()
                    .overlay(palette.border)

                AskMyNotesComposerBar(
                    palette: palette,
                    hasAIConsent: hasAIConsent,
                    hasNotesWithText: notesWithTextCount > 0,
                    isBusy: isAsking || isMutatingThread,
                    errorMessage: errorMessage,
                    canRetryLastQuestion: canRetryLastQuestion && lastAttemptedQuestion != nil,
                    isInputFocused: $isInputFocused,
                    onDismissError: {
                        errorMessage = nil
                        canRetryLastQuestion = false
                    },
                    onRetry: {
                        if let retryQuestion = lastAttemptedQuestion {
                            submitQuestion(
                                retryQuestion,
                                questionMessageID: lastAttemptedQuestionID ?? UUIDv7.generate(),
                                questionCreatedAt: lastAttemptedQuestionCreatedAt ?? Date(),
                                history: lastAttemptedHistory,
                                showPendingUserMessage: true
                            )
                        }
                    },
                    onSubmit: { rawQuestion in
                        startQuestionSubmission(rawQuestion, savedMessages: savedMessages)
                    }
                )
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle(navigationTitle(for: active))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!showBackToList)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isReadOnly && hasSavedContent {
                    Menu {
                        Button("New chat", systemImage: "square.and.pencil") {
                            onStartNewChat()
                        }

                        Button("Rename chat", systemImage: "pencil") {
                            renameRequest = AskMyNotesRenameRequest(
                                target: currentTarget,
                                initialTitle: active?.title ?? ""
                            )
                        }

                        Divider()

                        Button("Delete chat", systemImage: "trash", role: .destructive) {
                            deleteTarget = currentTarget
                        }
                    } label: {
                        Label("Chat actions", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(isAsking || isMutatingThread)
                }

                Button("Done") {
                    onDismissSheet()
                }
            }

            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    isInputFocused = false
                }
            }
        }
        .askMyNotesRenameAlert(item: $renameRequest) { target, rawTitle in
            performRenameThread(target: target, rawTitle: rawTitle)
        }
        .askMyNotesDeleteDialog(item: $deleteTarget) { target in
            performDeleteThread(target: target)
        }
        .onChange(of: savedMessages.map(\.id), initial: true) { _, savedIDs in
            let savedSet = Set(savedIDs)
            optimisticSavedMessages.removeAll { savedSet.contains($0.id) }
        }
        .onDisappear {
            askTask?.cancel()
            askTask = nil
            pendingUserMessage = nil
        }
    }

    private var scopeDescription: LocalizedStringKey {
        "Answers use only ^[\(notesWithTextCount) saved note](inflect: true) from this book."
    }

    private func cloudAIDisabledCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.headline)
                    .foregroundStyle(palette.reflectionAhaIcon)
                    .accessibilityHidden(true)

                Text("Cloud AI features are off")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            Text(
                "Turn on Cloud AI to ask questions across this book's notes. Your notes stay encrypted on your device and are processed in memory without server storage."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                onRequestAIConsent()
            } label: {
                Text("Enable Cloud AI")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    private func noNotesCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a note first")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Text("Record a voice note or write a thought in this book before asking questions.")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    private func starterPromptsCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Try asking")
                .font(AppTypography.footnote.weight(.semibold))
                .foregroundStyle(palette.textSecondary)

            ForEach(AskMyNotesValidation.suggestedQuestions, id: \.self) { suggestion in
                Button {
                    _ = startQuestionSubmission(suggestion, savedMessages: persistedThreadMessages())
                } label: {
                    HStack(spacing: 10) {
                        Text(suggestion)
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 8)

                        Image(systemName: "arrow.up.circle.fill")
                            .font(.body)
                            .foregroundStyle(palette.accentText)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(isAsking || isMutatingThread)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    private static func dayStartMessageIDs(
        for messages: [AskMyNotesMessage],
        calendar: Calendar = .current
    ) -> Set<String> {
        var result: Set<String> = []
        var previousDate: Date?
        for message in messages {
            if let previousDate, calendar.isDate(message.createdAt, inSameDayAs: previousDate) {
                continue
            }
            result.insert(message.id)
            previousDate = message.createdAt
        }
        return result
    }

    private func loadingCard(palette: AppPalette) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .tint(palette.accentText)
            Text("Searching your notes...")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    @discardableResult
    private func startQuestionSubmission(_ rawQuestion: String, savedMessages: [AskMyNotesMessage]) -> Bool {
        guard !isAsking, !isMutatingThread else { return false }
        guard hasAIConsent else {
            onRequestAIConsent()
            return false
        }
        guard notesWithTextCount > 0 else { return false }

        errorMessage = nil
        canRetryLastQuestion = false

        let cleanQuestion: String
        switch AskMyNotesValidation.validateQuestion(rawQuestion) {
        case let .success(validated):
            cleanQuestion = validated
        case let .failure(validationError):
            errorMessage = validationError.localizedDescription
            return false
        }

        let priorHistory = AskMyNotesValidation.buildHistory(from: committedMessages(from: savedMessages))
        hasPerformedInitialScroll = true
        isInputFocused = false
        submitQuestion(
            cleanQuestion,
            questionMessageID: UUIDv7.generate(),
            questionCreatedAt: Date(),
            history: priorHistory,
            showPendingUserMessage: true
        )
        return true
    }

    private func performRenameThread(target: AskMyNotesThreadTarget, rawTitle: String) {
        guard !isAsking, !isMutatingThread else { return }
        let cleanTitle: String
        switch AskMyNotesThreadTitle.validate(rawTitle) {
        case let .success(validated):
            cleanTitle = validated
        case let .failure(validationError):
            errorMessage = validationError.localizedDescription
            canRetryLastQuestion = false
            return
        }

        isMutatingThread = true
        errorMessage = nil
        canRetryLastQuestion = false

        Task {
            defer { isMutatingThread = false }
            do {
                let persistedThreadID = try await onRenameThread(target.threadID, cleanTitle)
                currentTarget = .thread(id: persistedThreadID)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }

    private func performDeleteThread(target: AskMyNotesThreadTarget) {
        guard !isAsking, !isMutatingThread else { return }
        isMutatingThread = true
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = nil
        lastAttemptedQuestionID = nil
        lastAttemptedQuestionCreatedAt = nil
        lastAttemptedHistory = []
        pendingUserMessage = nil
        optimisticSavedMessages.removeAll()

        Task {
            defer { isMutatingThread = false }
            do {
                try await onDeleteThread(target.threadID)
                onDidDeleteThread(target)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }

    private func submitQuestion(
        _ question: String,
        questionMessageID: String,
        questionCreatedAt: Date,
        history: [StatelessChatTurnInput],
        showPendingUserMessage: Bool
    ) {
        guard !isAsking, !isMutatingThread else { return }
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = question
        lastAttemptedQuestionID = questionMessageID
        lastAttemptedQuestionCreatedAt = questionCreatedAt
        lastAttemptedHistory = history

        if showPendingUserMessage {
            pendingUserMessage = AskMyNotesMessage(
                id: questionMessageID,
                threadID: currentTarget.threadID,
                role: .user,
                text: question,
                createdAt: questionCreatedAt
            )
        }

        isAsking = true
        askTask = Task {
            await performQuestionRequest(
                question,
                questionMessageID: questionMessageID,
                questionCreatedAt: questionCreatedAt,
                history: history
            )
        }
    }

    private func performQuestionRequest(
        _ question: String,
        questionMessageID: String,
        questionCreatedAt: Date,
        history: [StatelessChatTurnInput]
    ) async {
        defer {
            isAsking = false
            askTask = nil
        }

        let resolvedThreadID: String
        let adoptLegacy: Bool
        switch currentTarget {
        case let .thread(id):
            resolvedThreadID = id
            adoptLegacy = false
        case .legacy:
            resolvedThreadID = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: userBookID)
            adoptLegacy = true
        }

        do {
            let exchange = try await onAsk(
                resolvedThreadID,
                adoptLegacy,
                question,
                questionMessageID,
                questionCreatedAt,
                history
            )
            guard !Task.isCancelled else {
                pendingUserMessage = nil
                return
            }
            if currentTarget == .legacy {
                currentTarget = .thread(id: exchange.threadID)
            }
            let savedQuestion = AskMyNotesMessage(
                id: exchange.questionMessageID,
                threadID: exchange.threadID,
                role: .user,
                text: exchange.question,
                createdAt: exchange.questionCreatedAt
            )
            let savedAnswer = AskMyNotesMessage(
                id: exchange.answerMessageID,
                threadID: exchange.threadID,
                role: .assistant,
                text: exchange.result.answer,
                directQuotes: exchange.result.directQuotes,
                relatedNoteIDs: exchange.result.relatedNoteIDs,
                insufficientNotes: exchange.result.insufficientNotes,
                createdAt: exchange.answerCreatedAt
            )
            let existingIDs = Set(persistedThreadMessages().map(\.id))
            for message in [savedQuestion, savedAnswer] where !existingIDs.contains(message.id) {
                optimisticSavedMessages.append(message)
            }
            pendingUserMessage = nil
            lastAttemptedQuestion = nil
            lastAttemptedQuestionID = nil
            lastAttemptedQuestionCreatedAt = nil
            lastAttemptedHistory = []
        } catch {
            guard !AppErrorMapper.isCancellation(error) else {
                pendingUserMessage = nil
                return
            }
            if error == .consentRequired {
                pendingUserMessage = nil
                errorMessage = "Cloud AI features are off. Turn on Cloud AI to continue."
                onRequestAIConsent()
                return
            }
            let requiresProUpgrade: Bool =
                if case .proRequired = error {
                    true
                } else {
                    error.isMonthlyQuotaExceeded
                }
            if requiresProUpgrade {
                let upgradeMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
                pendingUserMessage = nil
                errorMessage = upgradeMessage
                onUpgradeToPro(upgradeMessage)
                return
            }
            if !error.isRetryable {
                pendingUserMessage = nil
            }
            errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            canRetryLastQuestion = error.isRetryable
        }
    }

    private func scrollToLatest(messages: [AskMyNotesMessage], using proxy: ScrollViewProxy) {
        let targetID = isAsking ? Self.loadingRowID : messages.last?.id
        guard let targetID else { return }
        let anchor: UnitPoint = (!isAsking && messages.last?.role == .assistant) ? .top : .bottom
        if reduceMotion {
            proxy.scrollTo(targetID, anchor: anchor)
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(targetID, anchor: anchor)
            }
        }
    }
}
