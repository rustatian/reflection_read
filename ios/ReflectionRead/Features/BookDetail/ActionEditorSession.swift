import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class ActionEditorSession {
    enum Mode: Equatable, Sendable {
        case create
        case edit(actionID: String)
    }

    enum PendingDiscardAction: Equatable, Sendable {
        case close
        case cancelDictation
        case followUp(BookDetailFollowUpAction)
    }

    let bookID: String
    let bookTitle: String
    let bookAuthor: String
    let mode: Mode
    let initialText: String
    let reflectionID: String?
    let nextSortOrder: Int
    let dictation: VoiceDictationController

    private let syncCoordinator: AppSyncCoordinator?
    private let onRequestAIConsent: () -> Void
    private let onUpgradeToPro: (String?) -> Void

    var text: String
    private(set) var isSaving = false
    private(set) var isStartingDictation = false
    private(set) var inlineError: BookDetailInlineErrorState?
    private(set) var discardDialogTitle: LocalizedStringResource = "Discard your action?"
    var pendingDiscardAction: PendingDiscardAction? {
        didSet {
            if let pendingDiscardAction {
                discardDialogTitle =
                    pendingDiscardAction == .cancelDictation
                    ? "Cancel recording?"
                    : "Discard your action?"
            }
        }
    }

    @ObservationIgnored private var latestHasAIConsent = false
    @ObservationIgnored private var latestIsReadOnly = false
    @ObservationIgnored private var textBeforeDiscard: String?

    init(
        bookID: String,
        bookTitle: String,
        bookAuthor: String,
        mode: Mode,
        initialText: String = "",
        reflectionID: String? = nil,
        nextSortOrder: Int = 0,
        syncCoordinator: AppSyncCoordinator?,
        dictation: VoiceDictationController = VoiceDictationController(),
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.mode = mode
        self.initialText = initialText
        self.reflectionID = reflectionID
        self.nextSortOrder = nextSortOrder
        self.syncCoordinator = syncCoordinator
        self.dictation = dictation
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        self.text = initialText
    }

    var title: String {
        switch mode {
        case .create: "Add my action item"
        case .edit: "Edit action"
        }
    }

    var hasUnsavedWork: Bool {
        if dictation.state == .recording || dictation.state == .transcribing {
            return true
        }
        let currentTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return switch mode {
        case .create:
            !currentTrimmed.isEmpty
        case .edit:
            currentTrimmed != initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func canSave(isReadOnly: Bool) -> Bool {
        guard !isReadOnly, !isSaving, !isStartingDictation, dictation.state == .idle else {
            return false
        }
        if case .success = ActionFormValidator.validate(text: text) {
            return true
        }
        return false
    }

    func updateAccessState(hasAIConsent: Bool, isReadOnly: Bool) {
        latestHasAIConsent = hasAIConsent
        latestIsReadOnly = isReadOnly
    }

    func clearError() {
        inlineError = nil
        dictation.clearError()
    }

    func startVoiceDictation(preferOnDevice: Bool) async {
        let hasAIConsent = latestHasAIConsent
        let isReadOnly = latestIsReadOnly
        guard !isReadOnly, !isSaving, !isStartingDictation, dictation.state == .idle else { return }
        if !preferOnDevice && !hasAIConsent {
            inlineError = BookDetailInlineErrorState(
                message: AppErrorMapper.message(for: APIError.consentRequired, context: .transcribeVoice),
                opensSettings: false,
                followUp: .requestAIConsent
            )
            return
        }
        guard let syncCoordinator else {
            inlineError = BookDetailInlineErrorState(
                message: "Transcription is unavailable right now. Type your action instead.",
                opensSettings: false,
                followUp: nil
            )
            return
        }

        textBeforeDiscard = nil
        clearError()
        let targetTitle = bookTitle
        let targetAuthor = bookAuthor

        isStartingDictation = true
        defer { isStartingDictation = false }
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
            inlineError = BookDetailInlineErrorState(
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
            inlineError = BookDetailInlineErrorState(
                message: message,
                opensSettings: false,
                followUp: nil
            )
        }
    }

    func handleDictationResult(_ result: Result<String, VoiceDictationController.Failure>) {
        switch result {
        case let .success(transcript):
            let existing = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if existing.isEmpty {
                text = transcript
            } else {
                text = "\(existing) \(transcript)"
            }
            inlineError = nil

        case let .failure(.api(apiError)):
            let message = AppErrorMapper.message(for: apiError, context: .transcribeVoice)
            let followUp: BookDetailFollowUpAction? =
                if apiError == .consentRequired {
                    .requestAIConsent
                } else if apiError.isMonthlyQuotaExceeded {
                    .upgradeToPro(message)
                } else {
                    nil
                }
            inlineError = BookDetailInlineErrorState(
                message: message,
                opensSettings: false,
                followUp: followUp
            )

        case .failure(.emptyTranscript), .failure(.unavailable), .failure(.localOnlyNoCloud):
            inlineError = BookDetailInlineErrorState(
                message: dictation.errorMessage ?? "Transcription is unavailable right now. Type your action instead.",
                opensSettings: false,
                followUp: nil
            )
        }
    }

    @discardableResult
    func requestAction(_ action: PendingDiscardAction) -> Bool {
        guard !isSaving else { return false }
        if action == .cancelDictation {
            if dictation.state == .recording || dictation.state == .transcribing {
                textBeforeDiscard = text
                pendingDiscardAction = .cancelDictation
            }
            return false
        }
        if hasUnsavedWork {
            textBeforeDiscard = text
            pendingDiscardAction = action
            return false
        }
        return executeAction(action)
    }

    func cancelPendingDiscard() {
        pendingDiscardAction = nil
        textBeforeDiscard = nil
    }

    @discardableResult
    func confirmPendingDiscard(_ action: PendingDiscardAction) -> Bool {
        if let textBeforeDiscard {
            text = textBeforeDiscard
            self.textBeforeDiscard = nil
        }
        pendingDiscardAction = nil
        dictation.cancel()
        inlineError = nil
        return executeAction(action)
    }

    func save(isReadOnly: Bool) async -> Bool {
        guard !isReadOnly, !latestIsReadOnly, !isSaving, !isStartingDictation, dictation.state == .idle else {
            return false
        }
        inlineError = nil

        let validatedText: String
        switch ActionFormValidator.validate(text: text) {
        case let .success(trimmed):
            validatedText = trimmed
        case let .failure(error):
            inlineError = BookDetailInlineErrorState(
                message: error.localizedDescription,
                opensSettings: false,
                followUp: nil
            )
            return false
        }

        guard let syncCoordinator else {
            inlineError = BookDetailInlineErrorState(
                message: AppErrorMapper.message(for: APIError.unavailable("Sync unavailable."), context: .saveAction),
                opensSettings: false,
                followUp: nil
            )
            return false
        }

        isSaving = true
        defer { isSaving = false }

        do {
            switch mode {
            case .create:
                let mutation = CreateBookActionMutation(
                    id: UUIDv7.generate(),
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: validatedText,
                    sortOrder: nextSortOrder
                )
                _ = try await syncCoordinator.createBookAction(mutation)
            case let .edit(actionID):
                let mutation = UpdateActionMutation(
                    id: actionID,
                    text: validatedText,
                    confirmationState: .confirmed
                )
                try await syncCoordinator.updateAction(mutation)
            }
            return true
        } catch {
            guard !AppErrorMapper.isCancellation(error) else { return false }
            inlineError = BookDetailInlineErrorState(
                message: AppErrorMapper.message(for: error, context: .saveAction),
                opensSettings: false,
                followUp: nil
            )
            return false
        }
    }

    func handleDisappear() {
        dictation.cancel()
    }

    private func executeAction(_ action: PendingDiscardAction) -> Bool {
        switch action {
        case .close:
            return true
        case .cancelDictation:
            return false
        case let .followUp(followUp):
            switch followUp {
            case .requestAIConsent:
                onRequestAIConsent()
            case let .upgradeToPro(message):
                onUpgradeToPro(message)
            }
            return false
        }
    }
}
