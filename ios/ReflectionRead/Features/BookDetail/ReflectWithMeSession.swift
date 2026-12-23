import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class ReflectWithMeSession {
    enum LoadState: Equatable, Sendable {
        case loading
        case ready
        case insufficientNotes
        case failed(String)
    }

    enum FollowUpAction: Equatable, Sendable {
        case requestAIConsent
        case upgradeToPro(String?)
    }

    struct InlineErrorState: Equatable, Sendable {
        let message: String
        let opensSettings: Bool
        let followUp: FollowUpAction?
    }

    enum PendingDiscardAction: Equatable, Identifiable, Sendable {
        case close
        case skip
        case anotherQuestion
        case cancelDictation
        case followUp(FollowUpAction)

        var id: String {
            switch self {
            case .close: "close"
            case .skip: "skip"
            case .anotherQuestion: "another-question"
            case .cancelDictation: "cancel-dictation"
            case .followUp(.requestAIConsent): "follow-up-consent"
            case .followUp(.upgradeToPro): "follow-up-upgrade"
            }
        }
    }

    let bookID: String
    let bookTitle: String
    let bookAuthor: String
    let dictation: VoiceDictationController

    private let syncCoordinator: AppSyncCoordinator?
    private let onRequestAIConsent: () -> Void
    private let onUpgradeToPro: (String?) -> Void

    private(set) var loadTrigger = 0
    private(set) var loadState: LoadState = .loading
    private(set) var currentQuestion: String?
    private(set) var relatedNoteIDs: [String] = []
    var answerText = ""
    var isEditing = false
    private(set) var usedVoiceDictation = false
    private(set) var isSaving = false
    private(set) var inlineError: InlineErrorState?
    var pendingDiscardAction: PendingDiscardAction?

    private var questionSessionGeneration: UInt64?
    private var sessionExcludedQuestions: [String] = []
    private var recordedDismissedKeys: Set<String> = []
    private var didSaveCurrentQuestion = false
    private var suppressDismissalRecord = false
    @ObservationIgnored private var latestHasAIConsent = false
    @ObservationIgnored private var latestIsReadOnly = false

    init(
        bookID: String,
        bookTitle: String,
        bookAuthor: String,
        syncCoordinator: AppSyncCoordinator?,
        dictation: VoiceDictationController = VoiceDictationController(),
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.syncCoordinator = syncCoordinator
        self.dictation = dictation
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
    }

    var hasUnsavedWork: Bool {
        !answerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || dictation.state == .recording
            || dictation.state == .transcribing
    }

    func canSaveAnswer(isReadOnly: Bool) -> Bool {
        guard !isReadOnly, !isSaving, dictation.state == .idle else {
            return false
        }
        if case .success = ReflectAnswerValidator.validateAnswer(answerText) {
            return true
        }
        return false
    }

    func clearError() {
        inlineError = nil
        dictation.clearError()
    }

    func updateAccessState(hasAIConsent: Bool, isReadOnly: Bool) {
        latestHasAIConsent = hasAIConsent
        latestIsReadOnly = isReadOnly
    }

    func loadQuestionIfNeeded(hasAIConsent: Bool, isReadOnly: Bool) async {
        guard loadState == .loading else { return }
        guard !isReadOnly else {
            loadState = .failed("This library is read-only right now.")
            return
        }
        guard hasAIConsent else {
            triggerFollowUp(.requestAIConsent)
            return
        }
        guard let syncCoordinator else {
            loadState = .failed("The AI service is unavailable right now. Your notes stay saved on this device.")
            return
        }

        let excluded = sessionExcludedQuestions
        let requestSessionGeneration = syncCoordinator.sessionGeneration
        do {
            let result = try await syncCoordinator.generateReflectQuestion(
                userBookID: bookID,
                sessionExcludedQuestions: excluded
            )
            guard !Task.isCancelled else { return }
            if result.insufficientNotes {
                currentQuestion = nil
                relatedNoteIDs = []
                questionSessionGeneration = nil
                loadState = .insufficientNotes
            } else {
                currentQuestion = result.question
                relatedNoteIDs = result.relatedNoteIDs
                questionSessionGeneration = requestSessionGeneration
                didSaveCurrentQuestion = false
                suppressDismissalRecord = false
                loadState = .ready
            }
        } catch APIError.consentRequired {
            guard !Task.isCancelled else { return }
            triggerFollowUp(.requestAIConsent)
        } catch {
            guard !Task.isCancelled, !AppErrorMapper.isCancellation(error) else { return }
            if error.isMonthlyQuotaExceeded {
                triggerFollowUp(.upgradeToPro(AppErrorMapper.message(for: error, context: .generateReflectQuestion)))
            } else {
                loadState = .failed(AppErrorMapper.message(for: error, context: .generateReflectQuestion))
            }
        }
    }

    func retryLoad(hasAIConsent: Bool, isReadOnly: Bool) {
        guard !isReadOnly else { return }
        guard hasAIConsent else {
            triggerFollowUp(.requestAIConsent)
            return
        }
        triggerReload()
    }

    func startVoiceDictation(preferOnDevice: Bool, hasAIConsent: Bool, isReadOnly: Bool) async {
        updateAccessState(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
        guard !isReadOnly, !isSaving else { return }
        if !preferOnDevice && !hasAIConsent {
            inlineError = InlineErrorState(
                message: AppErrorMapper.message(for: APIError.consentRequired, context: .transcribeVoice),
                opensSettings: false,
                followUp: .requestAIConsent
            )
            return
        }
        guard let syncCoordinator else {
            inlineError = InlineErrorState(
                message: "Transcription is unavailable right now. Type your answer instead.",
                opensSettings: false,
                followUp: nil
            )
            return
        }

        clearError()
        let targetTitle = bookTitle
        let targetAuthor = bookAuthor

        let started = await dictation.startRecording(
            transcribe: { [weak self] audioURL, durationSeconds in
                // Do not hold a strong self across the await so deallocation blocks cloud fallback.
                guard
                    let initialAccess = self.map({
                        (hasConsent: $0.latestHasAIConsent, isReadOnly: $0.latestIsReadOnly)
                    })
                else {
                    return .failed(.cancelled)
                }
                guard !initialAccess.isReadOnly else {
                    return .failed(.failedPrecondition("This library is read-only right now."))
                }
                let allowCloudAI = initialAccess.hasConsent
                if !preferOnDevice && !allowCloudAI {
                    return .failed(.consentRequired)
                }
                return await syncCoordinator.transcribeVoiceNote(
                    audioURL: audioURL,
                    durationSeconds: durationSeconds,
                    bookTitle: targetTitle,
                    bookAuthor: targetAuthor,
                    preferOnDevice: preferOnDevice,
                    allowCloudAI: allowCloudAI,
                    beforeCloudFallback: { [weak self] in
                        guard let self else {
                            return .failed(.cancelled)
                        }
                        guard !self.latestIsReadOnly else {
                            return .failed(.failedPrecondition("This library is read-only right now."))
                        }
                        if !self.latestHasAIConsent {
                            return preferOnDevice ? .localOnlyNoCloud : .failed(.consentRequired)
                        }
                        return nil
                    }
                )
            },
            onResult: { [weak self] result in
                self?.handleDictationResult(result)
            }
        )
        if !started, let message = dictation.errorMessage {
            inlineError = InlineErrorState(
                message: message,
                opensSettings: AppErrorMapper.fromMessage(message, context: .recordVoice).opensSettings,
                followUp: nil
            )
        }
    }

    func stopVoiceDictation(isReadOnly: Bool) {
        guard !isReadOnly else { return }
        dictation.stopAndTranscribe()
        if dictation.state == .idle, let message = dictation.errorMessage {
            inlineError = InlineErrorState(
                message: message,
                opensSettings: false,
                followUp: nil
            )
        }
    }

    func handleDictationResult(_ result: Result<String, VoiceDictationController.Failure>) {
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
            let message = AppErrorMapper.message(for: apiError, context: .transcribeVoice)
            let followUp: FollowUpAction? =
                if apiError == .consentRequired {
                    .requestAIConsent
                } else if apiError.isMonthlyQuotaExceeded {
                    .upgradeToPro(message)
                } else {
                    nil
                }
            // Keep the sheet open so an unsaved draft is never lost without explicit user action.
            inlineError = InlineErrorState(
                message: message,
                opensSettings: false,
                followUp: followUp
            )

        case .failure(.emptyTranscript), .failure(.unavailable), .failure(.localOnlyNoCloud):
            inlineError = InlineErrorState(
                message: dictation.errorMessage ?? "Transcription is unavailable right now. Type your answer instead.",
                opensSettings: false,
                followUp: nil
            )
        }
    }

    @discardableResult
    func requestAction(_ action: PendingDiscardAction, hasAIConsent: Bool, isReadOnly: Bool) -> Bool {
        guard !isSaving else { return false }
        if action == .anotherQuestion && isReadOnly {
            return false
        }
        if action == .cancelDictation {
            if dictation.state == .recording || dictation.state == .transcribing {
                pendingDiscardAction = .cancelDictation
            }
            return false
        }
        if hasUnsavedWork {
            pendingDiscardAction = action
            return false
        }
        return executeAction(action, hasAIConsent: hasAIConsent)
    }

    @discardableResult
    func confirmPendingDiscard(
        _ action: PendingDiscardAction,
        hasAIConsent: Bool,
        isReadOnly: Bool
    ) -> Bool {
        if action == .anotherQuestion && isReadOnly {
            return false
        }
        if action == .cancelDictation {
            dictation.cancel()
            inlineError = nil
            return false
        }
        dictation.cancel()
        answerText = ""
        inlineError = nil
        usedVoiceDictation = false
        isEditing = false
        return executeAction(action, hasAIConsent: hasAIConsent)
    }

    func saveAnswer(isReadOnly: Bool) async -> Bool {
        guard !isReadOnly, !isSaving, let question = currentQuestion, let syncCoordinator else {
            return false
        }
        inlineError = nil

        let validatedAnswer: String
        switch ReflectAnswerValidator.validateAnswer(answerText) {
        case let .success(trimmed):
            validatedAnswer = trimmed
        case let .failure(error):
            inlineError = InlineErrorState(
                message: error.localizedDescription,
                opensSettings: false,
                followUp: nil
            )
            return false
        }

        let cleanQuestion =
            ReflectAnswerValidator.sanitizeQuestion(question)?.clipped
            ?? ReflectAnswerValidator.clipScalars(question, limit: ReflectAnswerValidator.maxQuestionScalars)
        let mutation = SaveReflectAnswerMutation(
            userBookID: bookID,
            question: cleanQuestion,
            answer: validatedAnswer,
            relatedNoteIDs: relatedNoteIDs,
            answeredAt: .now
        )

        isSaving = true
        defer { isSaving = false }

        do {
            _ = try await syncCoordinator.saveReflectAnswer(mutation)
            didSaveCurrentQuestion = true
            return true
        } catch {
            guard !AppErrorMapper.isCancellation(error) else { return false }
            inlineError = InlineErrorState(
                message: AppErrorMapper.message(for: error, context: .saveReflectAnswer),
                opensSettings: false,
                followUp: nil
            )
            return false
        }
    }

    func handleDisappear() {
        dictation.cancel()
        if !didSaveCurrentQuestion {
            recordCurrentQuestionAsDismissed()
        }
    }

    private func executeAction(
        _ action: PendingDiscardAction,
        hasAIConsent: Bool
    ) -> Bool {
        switch action {
        case .close, .skip:
            recordCurrentQuestionAsDismissed()
            return true

        case .cancelDictation:
            return false

        case .anotherQuestion:
            recordCurrentQuestionAsDismissed()
            guard hasAIConsent else {
                triggerFollowUp(.requestAIConsent)
                return false
            }
            currentQuestion = nil
            relatedNoteIDs = []
            questionSessionGeneration = nil
            answerText = ""
            isEditing = false
            usedVoiceDictation = false
            didSaveCurrentQuestion = false
            triggerReload()
            return false

        case let .followUp(followUp):
            triggerFollowUp(followUp)
            return false
        }
    }

    private func triggerFollowUp(_ action: FollowUpAction) {
        suppressDismissalRecord = true
        switch action {
        case .requestAIConsent:
            onRequestAIConsent()
        case let .upgradeToPro(message):
            onUpgradeToPro(message)
        }
    }

    private func triggerReload() {
        clearError()
        loadState = .loading
        loadTrigger &+= 1
    }

    private func recordCurrentQuestionAsDismissed() {
        guard !suppressDismissalRecord, let question = currentQuestion else { return }
        guard let sanitized = ReflectAnswerValidator.sanitizeQuestion(question),
            recordedDismissedKeys.insert(sanitized.normalized).inserted
        else {
            return
        }
        sessionExcludedQuestions.append(sanitized.clipped)
        syncCoordinator?.recordDismissedReflectQuestion(
            sanitized.clipped,
            for: bookID,
            expectedSessionGeneration: questionSessionGeneration
        )
    }
}
