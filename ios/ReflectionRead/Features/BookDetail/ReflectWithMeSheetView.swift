import ReflectionReadCore
import SwiftData
import SwiftUI

struct ReflectWithMeSheetView: View {
    private enum LoadState: Equatable {
        case loading
        case ready
        case insufficientNotes
        case failed(String)
    }

    private enum PendingDiscardAction: String, Identifiable {
        case close
        case skip
        case anotherQuestion

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.openURL) private var openURL
    @Environment(\.modelContext) private var modelContext
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    let bookID: String
    let bookTitle: String
    let bookAuthor: String
    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var dictation = VoiceDictationController()
    @State private var loadState: LoadState = .loading
    @State private var currentQuestion: String?
    @State private var relatedNoteIDs: [String] = []
    @State private var sessionExcludedQuestions: [String] = []
    @State private var recordedDismissedKeys: Set<String> = []
    @State private var answerText = ""
    @State private var isEditing = false
    @State private var usedVoiceDictation = false
    @State private var isSaving = false
    @State private var didSaveCurrentQuestion = false
    @State private var hasStartedInitialLoad = false
    @State private var inlineError: String?
    @State private var questionTask: Task<Void, Never>?
    @State private var pendingDiscardAction: PendingDiscardAction?

    private var hasUnsavedWork: Bool {
        !answerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || dictation.state == .recording
            || dictation.state == .transcribing
    }

    private var canSaveAnswer: Bool {
        !isSaving
            && dictation.state == .idle
            && !answerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && answerText.unicodeScalars.count <= ReflectAnswerValidator.maxAnswerScalars
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 10) {
                Label("Reflect with me", systemImage: "sparkles")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer(minLength: 8)

                Button {
                    requestAction(.close)
                } label: {
                    Label("Close", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceSecondary, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
            }

            Label(bookTitle, systemImage: "book")
                .font(AppTypography.footnote)
                .foregroundStyle(palette.accentText)
                .lineLimit(2)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch loadState {
                    case .loading:
                        HStack(spacing: 12) {
                            ProgressView()
                                .tint(palette.accentText)
                            Text("Preparing a question from your notes...")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .padding(.top, 12)

                    case .insufficientNotes:
                        VStack(spacing: 16) {
                            ContentUnavailableView(
                                "Need a bit more material",
                                systemImage: "note.text",
                                description: Text("Add another note to this book and come back for a new question.")
                            )
                            Button("Close") {
                                dismiss()
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }

                    case let .failed(message):
                        InlineErrorBannerView(
                            message: message,
                            style: .error,
                            retryTitle: "Try again",
                            onRetry: startQuestionLoad
                        )

                    case .ready:
                        if let question = currentQuestion {
                            Text(question)
                                .font(AppTypography.sectionTitle)
                                .foregroundStyle(palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)

                            if let activeError = inlineError ?? dictation.errorMessage {
                                VStack(alignment: .leading, spacing: 10) {
                                    InlineErrorBannerView(
                                        message: activeError,
                                        style: .error,
                                        onDismiss: {
                                            inlineError = nil
                                            dictation.clearError()
                                        }
                                    )
                                    if AppErrorMapper.fromMessage(activeError, context: .recordVoice).opensSettings {
                                        Button("Open Settings") {
                                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                                openURL(url)
                                            }
                                        }
                                        .buttonStyle(SecondaryButtonStyle())
                                    }
                                }
                            }

                            switch dictation.state {
                            case .recording:
                                ReflectWithMeRecordingCardView(
                                    recorder: dictation.recorder,
                                    onStopAndTranscribe: { dictation.stopAndTranscribe() },
                                    onCancelRecording: { dictation.cancel() }
                                )

                            case .transcribing:
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack(spacing: 12) {
                                        ProgressView()
                                            .tint(palette.accentText)
                                        Text("Transcribing your answer...")
                                            .font(AppTypography.subheadline)
                                            .foregroundStyle(palette.textPrimary)
                                    }
                                    Button("Cancel") {
                                        dictation.cancel()
                                    }
                                    .buttonStyle(SecondaryButtonStyle())
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .editorialCard(cornerRadius: 18, background: palette.surfaceSecondary)

                            case .idle:
                                if isEditing || !answerText.isEmpty {
                                    ReflectWithMeEditorView(
                                        answerText: $answerText,
                                        usedVoiceDictation: usedVoiceDictation,
                                        isSaving: isSaving,
                                        canSave: canSaveAnswer,
                                        onRecord: startVoiceDictation,
                                        onSave: {
                                            Task {
                                                await saveAnswer()
                                            }
                                        }
                                    )
                                } else {
                                    VStack(spacing: 12) {
                                        Button(action: startVoiceDictation) {
                                            Label("Record my answer", systemImage: "mic")
                                        }
                                        .buttonStyle(PrimaryButtonStyle())

                                        Button {
                                            isEditing = true
                                        } label: {
                                            Label("Type my answer", systemImage: "keyboard")
                                        }
                                        .buttonStyle(SecondaryButtonStyle())
                                    }
                                }

                                HStack {
                                    Button {
                                        requestAction(.anotherQuestion)
                                    } label: {
                                        Label("Another question", systemImage: "arrow.triangle.2.circlepath")
                                            .font(.system(.footnote, design: .default, weight: .semibold))
                                            .foregroundStyle(palette.textPrimary)
                                            .frame(minHeight: 44, alignment: .leading)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)

                                    Spacer()

                                    Button {
                                        requestAction(.skip)
                                    } label: {
                                        Text("Skip")
                                            .font(.system(.footnote, design: .default, weight: .semibold))
                                            .foregroundStyle(palette.textSecondary)
                                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.top, 4)
                                .disabled(isSaving)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(hasUnsavedWork || isSaving)
        .task {
            guard !hasStartedInitialLoad else { return }
            hasStartedInitialLoad = true
            startQuestionLoad()
        }
        .onDisappear {
            questionTask?.cancel()
            questionTask = nil
            dictation.cancel()
            if !didSaveCurrentQuestion {
                recordCurrentQuestionAsDismissed()
            }
        }
        .confirmationDialog(
            "Discard your answer?",
            item: $pendingDiscardAction,
            titleVisibility: .visible
        ) { action in
            Button("Discard", role: .destructive) {
                performDiscard(action)
            }
            Button("Keep editing", role: .cancel) {}
        } message: { _ in
            Text("Your draft answer or active recording will be deleted.")
        }
    }

    private func requestAction(_ action: PendingDiscardAction) {
        guard !isSaving else { return }
        if hasUnsavedWork {
            pendingDiscardAction = action
        } else {
            executeAction(action)
        }
    }

    private func performDiscard(_ action: PendingDiscardAction) {
        dictation.cancel()
        answerText = ""
        inlineError = nil
        usedVoiceDictation = false
        isEditing = false
        executeAction(action)
    }

    private func executeAction(_ action: PendingDiscardAction) {
        switch action {
        case .close, .skip:
            recordCurrentQuestionAsDismissed()
            dismiss()
        case .anotherQuestion:
            recordCurrentQuestionAsDismissed()
            currentQuestion = nil
            relatedNoteIDs = []
            answerText = ""
            isEditing = false
            usedVoiceDictation = false
            didSaveCurrentQuestion = false
            inlineError = nil
            dictation.clearError()
            startQuestionLoad()
        }
    }

    private func recordCurrentQuestionAsDismissed() {
        guard let question = currentQuestion else { return }
        let normalized = ReflectAnswerValidator.normalizeQuestion(question)
        guard !normalized.isEmpty, recordedDismissedKeys.insert(normalized).inserted else {
            return
        }
        sessionExcludedQuestions.append(question)
        syncCoordinator?.recordDismissedReflectQuestion(question, for: bookID)
    }

    private func startQuestionLoad() {
        questionTask?.cancel()
        inlineError = nil
        dictation.clearError()
        loadState = .loading

        guard let syncCoordinator else {
            loadState = .failed("The AI service is unavailable right now. Your notes stay saved on this device.")
            return
        }

        let excluded = sessionExcludedQuestions
        questionTask = Task {
            await loadQuestion(using: syncCoordinator, excludedQuestions: excluded)
        }
    }

    private func loadQuestion(using syncCoordinator: AppSyncCoordinator, excludedQuestions: [String]) async {
        defer { questionTask = nil }
        do {
            let result = try await syncCoordinator.generateReflectQuestion(
                userBookID: bookID,
                sessionExcludedQuestions: excludedQuestions
            )
            guard !Task.isCancelled else { return }
            if result.insufficientNotes {
                currentQuestion = nil
                relatedNoteIDs = []
                loadState = .insufficientNotes
            } else {
                currentQuestion = result.question
                relatedNoteIDs = result.relatedNoteIDs
                didSaveCurrentQuestion = false
                loadState = .ready
            }
        } catch APIError.consentRequired {
            guard !Task.isCancelled else { return }
            onRequestAIConsent()
        } catch {
            guard !Task.isCancelled, !AppErrorMapper.isCancellation(error) else { return }
            if error.isMonthlyQuotaExceeded {
                onUpgradeToPro(AppErrorMapper.message(for: error, context: .generateReflectQuestion))
            } else {
                loadState = .failed(AppErrorMapper.message(for: error, context: .generateReflectQuestion))
            }
        }
    }

    private func startVoiceDictation() {
        guard !isSaving else { return }
        if !preferOnDeviceSpeech && !hasAIConsent {
            onRequestAIConsent()
            return
        }
        guard let syncCoordinator else {
            inlineError = "Transcription is unavailable right now. Type your answer instead."
            return
        }

        inlineError = nil
        let targetTitle = bookTitle
        let targetAuthor = bookAuthor
        let preferOnDevice = preferOnDeviceSpeech
        let allowCloud = hasAIConsent

        Task {
            await dictation.startRecording(
                transcribe: { audioURL, durationSeconds in
                    await syncCoordinator.transcribeVoiceNote(
                        audioURL: audioURL,
                        durationSeconds: durationSeconds,
                        bookTitle: targetTitle,
                        bookAuthor: targetAuthor,
                        preferOnDevice: preferOnDevice,
                        allowCloudAI: allowCloud
                    )
                },
                onResult: { result in
                    handleDictationResult(result)
                }
            )
        }
    }

    private func handleDictationResult(_ result: Result<String, VoiceDictationController.Failure>) {
        switch result {
        case let .success(transcript):
            let existing = answerText.trimmingCharacters(in: .whitespacesAndNewlines)
            if existing.isEmpty {
                answerText = transcript
            } else {
                answerText = "\(existing)\n\n\(transcript)"
            }
            usedVoiceDictation = true
            isEditing = true
            inlineError = nil

        case let .failure(.api(apiError)):
            if apiError == .consentRequired {
                onRequestAIConsent()
            } else if apiError.isMonthlyQuotaExceeded {
                onUpgradeToPro(AppErrorMapper.message(for: apiError, context: .transcribeVoice))
            }

        case .failure(.emptyTranscript), .failure(.unavailable), .failure(.localOnlyNoCloud):
            break
        }
    }

    private func saveAnswer() async {
        guard !isSaving, let question = currentQuestion else { return }
        inlineError = nil

        let validatedAnswer: String
        switch ReflectAnswerValidator.validateAnswer(answerText) {
        case let .success(trimmed):
            validatedAnswer = trimmed
        case let .failure(error):
            inlineError = error.localizedDescription
            return
        }

        let cleanQuestion = ReflectAnswerValidator.clipScalars(
            question.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: ReflectAnswerValidator.maxQuestionScalars
        )
        let mutation = SaveReflectAnswerMutation(
            userBookID: bookID,
            question: cleanQuestion,
            answer: validatedAnswer,
            relatedNoteIDs: relatedNoteIDs,
            answeredAt: .now
        )

        isSaving = true
        defer { isSaving = false }

        if let syncCoordinator {
            do {
                _ = try await syncCoordinator.saveReflectAnswer(mutation)
                didSaveCurrentQuestion = true
                dismiss()
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                inlineError = AppErrorMapper.message(for: error, context: .saveReflectAnswer)
            }
        } else {
            let local = LocalReflectAnswer(
                id: mutation.id,
                userBookID: mutation.userBookID,
                question: mutation.question,
                answer: mutation.answer,
                relatedNoteIDs: mutation.relatedNoteIDs,
                answeredAt: mutation.answeredAt,
                updatedAt: mutation.answeredAt
            )
            modelContext.insert(local)
            do {
                try modelContext.save()
                didSaveCurrentQuestion = true
                dismiss()
            } catch {
                inlineError = AppErrorMapper.message(for: error, context: .saveReflectAnswer)
            }
        }
    }
}
