import ReflectionReadCore
import SwiftUI

struct AskMyNotesSheetView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let bookTitle: String
    let notes: [LocalNote]
    let hasAIConsent: Bool
    @Binding var messages: [AskMyNotesMessage]
    let onAsk:
        @MainActor (_ question: String, _ history: [StatelessChatTurnInput]) async throws(APIError) ->
            AskBookNotesResult
    let onSelectNote: (String) -> Void
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var isAsking = false
    @State private var errorMessage: String?
    @State private var canRetryLastQuestion = false
    @State private var lastAttemptedQuestion: String?
    @State private var lastAttemptedHistory: [StatelessChatTurnInput] = []
    @State private var pendingUserMessageID: String?
    @State private var askTask: Task<Void, Never>?
    @FocusState private var isInputFocused: Bool

    private static let loadingRowID = "ask-my-notes-loading"

    private var notesWithTextCount: Int {
        notes.count(where: \.hasContent)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let notesByID = Dictionary(
            notes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            scopeCard(palette: palette)

                            if !hasAIConsent {
                                cloudAIDisabledCard(palette: palette)
                            } else if notesWithTextCount == 0 {
                                noNotesCard(palette: palette)
                            } else if messages.isEmpty && !isAsking {
                                starterPromptsCard(palette: palette)
                            }

                            ForEach(messages) { message in
                                messageRow(message, notesByID: notesByID, palette: palette)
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
                    .onChange(of: messages.count) { _, _ in
                        scrollToLatest(using: scrollProxy)
                    }
                    .onChange(of: isAsking) { _, asking in
                        if asking {
                            scrollToLatest(using: scrollProxy)
                        }
                    }
                }

                Divider()
                    .overlay(palette.border)

                AskMyNotesComposerBar(
                    palette: palette,
                    hasAIConsent: hasAIConsent,
                    hasNotesWithText: notesWithTextCount > 0,
                    isAsking: isAsking,
                    errorMessage: errorMessage,
                    canRetryLastQuestion: canRetryLastQuestion && lastAttemptedQuestion != nil,
                    isInputFocused: $isInputFocused,
                    onDismissError: {
                        errorMessage = nil
                        canRetryLastQuestion = false
                    },
                    onRetry: {
                        if let retryQuestion = lastAttemptedQuestion {
                            submitQuestion(retryQuestion, history: lastAttemptedHistory, appendUserMessage: false)
                        }
                    },
                    onSubmit: { rawQuestion in
                        startQuestionSubmission(rawQuestion)
                    }
                )
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Ask My Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !messages.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Clear", action: clearConversation)
                            .disabled(isAsking)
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
            .onDisappear {
                askTask?.cancel()
                askTask = nil
                removePendingUserMessageIfNeeded()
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
                .disabled(isAsking)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16)
    }

    @ViewBuilder
    private func messageRow(
        _ message: AskMyNotesMessage,
        notesByID: [String: LocalNote],
        palette: AppPalette
    ) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 36)
                Text(message.text)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.onAccent)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        } else {
            assistantCard(message, notesByID: notesByID, palette: palette)
        }
    }

    private func assistantCard(
        _ message: AskMyNotesMessage,
        notesByID: [String: LocalNote],
        palette: AppPalette
    ) -> some View {
        let resolvedRelatedNotes = message.relatedNoteIDs.compactMap { notesByID[$0] }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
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
                        quoteExcerptRow(quote, notesByID: notesByID, palette: palette)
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
                        relatedNoteRow(note, palette: palette)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func quoteExcerptRow(
        _ quote: AskBookNotesQuote,
        notesByID: [String: LocalNote],
        palette: AppPalette
    ) -> some View {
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

    private func relatedNoteRow(_ note: LocalNote, palette: AppPalette) -> some View {
        let timestamp = note.createdAt.readerTimestamp
        let previewText = notePreviewText(note)

        return Button {
            onSelectNote(note.id)
            dismiss()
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

    private func notePreviewText(_ note: LocalNote) -> String {
        note.trimmedSummary ?? note.trimmedContent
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
        guard !isAsking else { return false }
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

        let priorHistory = AskMyNotesValidation.buildHistory(
            from: messages.filter { $0.id != pendingUserMessageID }
        )
        isInputFocused = false
        submitQuestion(cleanQuestion, history: priorHistory, appendUserMessage: true)
        return true
    }

    private func clearConversation() {
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = nil
        lastAttemptedHistory = []
        pendingUserMessageID = nil
        messages.removeAll()
    }

    private func removePendingUserMessageIfNeeded() {
        guard let pendingID = pendingUserMessageID else { return }
        pendingUserMessageID = nil
        messages.removeAll { $0.id == pendingID }
    }

    private func submitQuestion(
        _ question: String,
        history: [StatelessChatTurnInput],
        appendUserMessage: Bool
    ) {
        guard !isAsking else { return }
        errorMessage = nil
        canRetryLastQuestion = false
        lastAttemptedQuestion = question
        lastAttemptedHistory = history

        if appendUserMessage {
            removePendingUserMessageIfNeeded()
            let userMessage = AskMyNotesMessage(role: .user, text: question)
            pendingUserMessageID = userMessage.id
            messages.append(userMessage)
        }

        isAsking = true
        askTask = Task {
            await performQuestionRequest(question, history: history)
        }
    }

    private func performQuestionRequest(
        _ question: String,
        history: [StatelessChatTurnInput]
    ) async {
        defer {
            isAsking = false
            askTask = nil
        }

        do {
            let result = try await onAsk(question, history)
            guard !Task.isCancelled else {
                removePendingUserMessageIfNeeded()
                return
            }
            pendingUserMessageID = nil
            messages.append(
                AskMyNotesMessage(
                    role: .assistant,
                    text: result.answer,
                    directQuotes: result.directQuotes,
                    relatedNoteIDs: result.relatedNoteIDs,
                    insufficientNotes: result.insufficientNotes
                )
            )
            lastAttemptedQuestion = nil
            lastAttemptedHistory = []
        } catch {
            guard !AppErrorMapper.isCancellation(error) else {
                removePendingUserMessageIfNeeded()
                return
            }
            if error == .consentRequired {
                removePendingUserMessageIfNeeded()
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
                removePendingUserMessageIfNeeded()
                errorMessage = upgradeMessage
                onUpgradeToPro(upgradeMessage)
                return
            }
            if !error.isRetryable {
                removePendingUserMessageIfNeeded()
            }
            errorMessage = AppErrorMapper.message(for: error, context: .askBookNotes)
            canRetryLastQuestion = error.isRetryable
        }
    }

    private func scrollToLatest(using proxy: ScrollViewProxy) {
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

private struct AskMyNotesComposerBar: View {
    let palette: AppPalette
    let hasAIConsent: Bool
    let hasNotesWithText: Bool
    let isAsking: Bool
    let errorMessage: String?
    let canRetryLastQuestion: Bool
    let isInputFocused: FocusState<Bool>.Binding
    let onDismissError: () -> Void
    let onRetry: () -> Void
    let onSubmit: (String) -> Bool

    @State private var draftQuestion = ""

    private var canSubmit: Bool {
        hasAIConsent && hasNotesWithText && !isAsking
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

                    if canRetryLastQuestion, !isAsking {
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
