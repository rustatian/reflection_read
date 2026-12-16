import ReflectionReadCore
import SwiftData
import SwiftUI

struct AskMyNotesSheetView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    @Query private var persistedMessages: [LocalAskNoteMessage]

    let userBookID: String
    let bookTitle: String
    let notes: [LocalNote]
    let hasAIConsent: Bool
    let onAsk:
        @MainActor (
            _ question: String,
            _ questionMessageID: String,
            _ questionCreatedAt: Date,
            _ history: [StatelessChatTurnInput]
        ) async throws(APIError) -> SavedAskBookNotesExchange
    let onClearHistory: @MainActor () async throws(APIError) -> Void
    let onSelectNote: (String) -> Void
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var savedMessages: [AskMyNotesMessage] = []
    @State private var isAsking = false
    @State private var isClearing = false
    @State private var showClearConfirmation = false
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

    private struct PersistedMessageKey: Equatable {
        let id: String
        let updatedAt: Date
    }

    init(
        userBookID: String,
        bookTitle: String,
        notes: [LocalNote],
        hasAIConsent: Bool,
        onAsk:
            @escaping @MainActor (
                _ question: String,
                _ questionMessageID: String,
                _ questionCreatedAt: Date,
                _ history: [StatelessChatTurnInput]
            ) async throws(APIError) -> SavedAskBookNotesExchange,
        onClearHistory: @escaping @MainActor () async throws(APIError) -> Void,
        onSelectNote: @escaping (String) -> Void,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void
    ) {
        self.userBookID = userBookID
        self.bookTitle = bookTitle
        self.notes = notes
        self.hasAIConsent = hasAIConsent
        self.onAsk = onAsk
        self.onClearHistory = onClearHistory
        self.onSelectNote = onSelectNote
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        let targetBookID = userBookID
        _persistedMessages = Query(
            filter: #Predicate<LocalAskNoteMessage> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [
                SortDescriptor(\LocalAskNoteMessage.createdAt, order: .forward),
                SortDescriptor(\LocalAskNoteMessage.id, order: .forward),
            ]
        )
    }

    private var persistedMessageKeys: [PersistedMessageKey] {
        persistedMessages.map { PersistedMessageKey(id: $0.id, updatedAt: $0.updatedAt) }
    }

    private var notesWithTextCount: Int {
        notes.count(where: \.hasContent)
    }

    private var committedMessages: [AskMyNotesMessage] {
        let savedIDs = Set(savedMessages.map(\.id))
        let pendingCommit = optimisticSavedMessages.filter { !savedIDs.contains($0.id) }
        return savedMessages + pendingCommit
    }

    private var displayedMessages: [AskMyNotesMessage] {
        guard let pendingUserMessage, !committedMessages.contains(where: { $0.id == pendingUserMessage.id }) else {
            return committedMessages
        }
        return committedMessages + [pendingUserMessage]
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let notesByID = Dictionary(
            notes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let messages = displayedMessages
        let dayStartIDs = Self.dayStartMessageIDs(for: messages, calendar: calendar)

        NavigationStack {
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
                                                dismiss()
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
                        isBusy: isAsking || isClearing,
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
            .navigationTitle("Ask My Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isReadOnly && !committedMessages.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Clear") {
                            showClearConfirmation = true
                        }
                        .disabled(isAsking || isClearing)
                        .confirmationDialog(
                            "Clear Conversation?",
                            isPresented: $showClearConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button("Clear History", role: .destructive) {
                                performClearHistory()
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This removes saved Ask My Notes messages for this book. Your notes stay unchanged.")
                        }
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }

                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        isInputFocused = false
                    }
                }
            }
            .onChange(of: persistedMessageKeys, initial: true) { _, _ in
                let mapped = persistedMessages.map(AskMyNotesMessage.init(localMessage:))
                savedMessages = mapped
                let savedIDs = Set(mapped.map(\.id))
                optimisticSavedMessages.removeAll { savedIDs.contains($0.id) }
            }
            .onDisappear {
                askTask?.cancel()
                askTask = nil
                pendingUserMessage = nil
            }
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

    private var scopeDescription: String {
        let countLabel = notesWithTextCount == 1 ? "1 saved note" : "\(notesWithTextCount) saved notes"
        return "Answers use only \(countLabel) and transcripts from this book."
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
                .disabled(isAsking || isClearing)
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
        guard !isAsking, !isClearing else { return false }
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

    private func performClearHistory() {
        guard !isAsking, !isClearing else { return }
        isClearing = true
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = nil
        lastAttemptedQuestionID = nil
        lastAttemptedQuestionCreatedAt = nil
        lastAttemptedHistory = []
        pendingUserMessage = nil
        optimisticSavedMessages.removeAll()

        Task {
            defer { isClearing = false }
            do {
                try await onClearHistory()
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
        guard !isAsking, !isClearing else { return }
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = question
        lastAttemptedQuestionID = questionMessageID
        lastAttemptedQuestionCreatedAt = questionCreatedAt
        lastAttemptedHistory = history

        if showPendingUserMessage {
            pendingUserMessage = AskMyNotesMessage(
                id: questionMessageID,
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

        do {
            let exchange = try await onAsk(question, questionMessageID, questionCreatedAt, history)
            guard !Task.isCancelled else {
                clearFailedPendingQuestion()
                return
            }
            let savedQuestion = AskMyNotesMessage(
                id: exchange.questionMessageID,
                role: .user,
                text: exchange.question,
                createdAt: exchange.questionCreatedAt
            )
            let savedAnswer = AskMyNotesMessage(
                id: exchange.answerMessageID,
                role: .assistant,
                text: exchange.result.answer,
                directQuotes: exchange.result.directQuotes,
                relatedNoteIDs: exchange.result.relatedNoteIDs,
                insufficientNotes: exchange.result.insufficientNotes,
                createdAt: exchange.answerCreatedAt
            )
            let existingIDs = Set(savedMessages.map(\.id))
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
