import ReflectionReadCore
import SwiftUI

struct AskMyNotesConversationView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    let userBookID: String
    let bookTitle: String
    let initialTarget: AskMyNotesThreadTarget
    let threadSummaries: [AskMyNotesThreadSummary]
    let allBookMessages: [AskMyNotesMessage]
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
    @State private var showDeleteConfirmation = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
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
        allBookMessages: [AskMyNotesMessage],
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
        self.initialTarget = initialTarget
        self.threadSummaries = threadSummaries
        self.allBookMessages = allBookMessages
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

    private var persistedMessagesForThread: [AskMyNotesMessage] {
        switch currentTarget {
        case let .thread(id):
            allBookMessages.filter { $0.threadID == id }
        case .legacy:
            allBookMessages.filter { $0.threadID == nil }
        }
    }

    private var committedMessages: [AskMyNotesMessage] {
        let savedIDs = Set(persistedMessagesForThread.map(\.id))
        let pendingCommit = optimisticSavedMessages.filter { !savedIDs.contains($0.id) }
        return persistedMessagesForThread + pendingCommit
    }

    private var displayedMessages: [AskMyNotesMessage] {
        guard let pendingUserMessage, !committedMessages.contains(where: { $0.id == pendingUserMessage.id }) else {
            return committedMessages
        }
        return committedMessages + [pendingUserMessage]
    }

    private var activeSummary: AskMyNotesThreadSummary? {
        threadSummaries.first { $0.target == currentTarget }
    }

    private var navigationTitleText: String {
        activeSummary?.title ?? AskMyNotesThreadTitle.fallbackTitle
    }

    private var showBackToList: Bool {
        !threadSummaries.isEmpty
    }

    private var hasSavedThreadContent: Bool {
        !committedMessages.isEmpty || activeSummary != nil
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let notesByID = Dictionary(
            notes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let messages = displayedMessages
        let dayStartIDs = Self.dayStartMessageIDs(for: messages, calendar: calendar)

        VStack(spacing: 0) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        scopeCard(palette: palette)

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
                .task(id: persistedMessagesForThread.isEmpty) {
                    guard !hasPerformedInitialScroll, let lastID = displayedMessages.last?.id else { return }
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
                        startQuestionSubmission(rawQuestion)
                    }
                )
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!showBackToList)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isReadOnly && hasSavedThreadContent {
                    Menu {
                        Button("New chat", systemImage: "square.and.pencil") {
                            onStartNewChat()
                        }

                        Button("Rename chat", systemImage: "pencil") {
                            renameDraft = navigationTitleText
                            showRenameAlert = true
                        }

                        Divider()

                        Button("Delete chat", systemImage: "trash", role: .destructive) {
                            showDeleteConfirmation = true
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
        .askMyNotesRenameAlert(
            isPresented: $showRenameAlert,
            draftTitle: $renameDraft,
            onSave: performRenameThread,
            onCancel: {}
        )
        .askMyNotesDeleteDialog(
            isPresented: $showDeleteConfirmation,
            onConfirm: performDeleteThread,
            onCancel: {}
        )
        .onChange(of: persistedMessagesForThread.map(\.id), initial: true) { _, savedIDs in
            let savedSet = Set(savedIDs)
            optimisticSavedMessages.removeAll { savedSet.contains($0.id) }
        }
        .onDisappear {
            askTask?.cancel()
            askTask = nil
            pendingUserMessage = nil
        }
    }

    private func scopeCard(palette: AppPalette) -> some View {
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
            "Answers use only 1 saved note and transcript from this book."
        } else {
            "Answers use only \(notesWithTextCount) saved notes and transcripts from this book."
        }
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
                    _ = startQuestionSubmission(suggestion)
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
                            .foregroundStyle(palette.accent)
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
                .tint(palette.accent)
            Text("Searching your notes...")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    @discardableResult
    private func startQuestionSubmission(_ rawQuestion: String) -> Bool {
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

        let priorHistory = AskMyNotesValidation.buildHistory(from: committedMessages)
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

    private func performRenameThread(_ rawTitle: String) {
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
        let targetThreadID = currentTarget.threadID

        Task {
            defer { isMutatingThread = false }
            do {
                let persistedThreadID = try await onRenameThread(targetThreadID, cleanTitle)
                currentTarget = .thread(id: persistedThreadID)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }

    private func performDeleteThread() {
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
        let deletedTarget = currentTarget

        Task {
            defer { isMutatingThread = false }
            do {
                try await onDeleteThread(deletedTarget.threadID)
                onDidDeleteThread(deletedTarget)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            }
        }
    }

    private func clearFailedPendingQuestion() {
        pendingUserMessage = nil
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
                clearFailedPendingQuestion()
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
            let existingIDs = Set(persistedMessagesForThread.map(\.id))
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
                clearFailedPendingQuestion()
                return
            }
            if error == .consentRequired {
                clearFailedPendingQuestion()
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
                clearFailedPendingQuestion()
                errorMessage = upgradeMessage
                onUpgradeToPro(upgradeMessage)
                return
            }
            if !error.isRetryable {
                clearFailedPendingQuestion()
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

private struct AskMyNotesDayDividerView: View {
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

private struct AskMyNotesUserMessageView: View {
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
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text(createdAt, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(palette.textSecondary)
                    .padding(.trailing, 4)
            }
        }
    }
}

private struct AskMyNotesAssistantCardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let message: AskMyNotesMessage
    let notesByID: [String: LocalNote]
    let palette: AppPalette
    let onSelectNote: (String) -> Void

    var body: some View {
        let resolvedRelatedNotes = message.relatedNoteIDs.compactMap { notesByID[$0] }
        let badge = HStack(spacing: 6) {
            Image(systemName: message.insufficientNotes ? "info.circle" : "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(message.insufficientNotes ? palette.reflectionAhaIcon : palette.accent)
                .accessibilityHidden(true)

            Text(message.insufficientNotes ? "Not enough info in your notes" : "Grounded in your notes")
                .font(AppTypography.chip)
                .foregroundStyle(message.insufficientNotes ? palette.reflectionAhaIcon : palette.accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            message.insufficientNotes ? palette.reflectionAha : palette.chipBackground,
            in: Capsule()
        )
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
                .fill(palette.accent)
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
                    .foregroundStyle(palette.accent)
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

private struct AskMyNotesComposerBar: View {
    let palette: AppPalette
    let hasAIConsent: Bool
    let hasNotesWithText: Bool
    let isBusy: Bool
    let errorMessage: String?
    let canRetryLastQuestion: Bool
    let isInputFocused: FocusState<Bool>.Binding
    let onDismissError: () -> Void
    let onRetry: () -> Void
    let onSubmit: (String) -> Bool

    @State private var draftQuestion = ""

    private var canSubmit: Bool {
        hasAIConsent && hasNotesWithText && !isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    InlineErrorBannerView(
                        message: errorMessage,
                        style: .error,
                        onDismiss: onDismissError
                    )

                    if canRetryLastQuestion, !isBusy {
                        Button("Try again", action: onRetry)
                            .font(AppTypography.footnote.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                            .buttonStyle(.plain)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("Ask about your notes...", text: $draftQuestion, axis: .vertical)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1...4)
                    .focused(isInputFocused)
                    .disabled(!canSubmit)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .accessibilityLabel("Question about your notes")

                Button {
                    if onSubmit(draftQuestion) {
                        draftQuestion = ""
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(canSubmit ? palette.onAccent : palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .background(
                            canSubmit
                                ? palette.accentGradient
                                : LinearGradient(
                                    colors: [palette.surfaceSecondary, palette.surfaceSecondary],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                            in: Circle()
                        )
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .accessibilityLabel("Send question")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.canvas)
    }
}
