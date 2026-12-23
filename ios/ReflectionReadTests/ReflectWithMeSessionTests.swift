import Foundation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

@MainActor
struct ReflectWithMeSessionTests {
    private func makeSession(
        syncCoordinator: AppSyncCoordinator? = nil,
        onConsent: @escaping () -> Void = {},
        onUpgrade: @escaping (String?) -> Void = { _ in }
    ) -> ReflectWithMeSession {
        ReflectWithMeSession(
            bookID: "book-1",
            bookTitle: "The Culture Code",
            bookAuthor: "Daniel Coyle",
            syncCoordinator: syncCoordinator,
            dictation: VoiceDictationController(
                audioDirectory: FileManager.default.temporaryDirectory
                    .appending(path: "session-test-\(UUID().uuidString)", directoryHint: .isDirectory)
            ),
            onRequestAIConsent: onConsent,
            onUpgradeToPro: onUpgrade
        )
    }

    @Test
    func dictationConsentAndQuotaErrorsPreserveDraftWithoutClosingSheet() {
        var consentCalls = 0
        var upgradeCalls = 0
        let session = makeSession(
            onConsent: { consentCalls += 1 },
            onUpgrade: { _ in upgradeCalls += 1 }
        )
        session.answerText = "My draft thought."

        session.handleDictationResult(.failure(.api(.consentRequired)))
        #expect(consentCalls == 0)
        #expect(session.answerText == "My draft thought.")
        #expect(session.inlineError?.followUp == .requestAIConsent)

        let quotaError = APIError.resourceExhausted("monthly ai quota exceeded: monthly transcription quota reached")
        session.handleDictationResult(.failure(.api(quotaError)))
        #expect(upgradeCalls == 0)
        #expect(session.answerText == "My draft thought.")
        if case .upgradeToPro = session.inlineError?.followUp {
            // Expected follow-up action.
        } else {
            Issue.record("Expected upgradeToPro follow-up action.")
        }

        // Triggering the follow-up while a draft exists opens discard confirmation first.
        let dismissed = session.requestAction(.followUp(.requestAIConsent), hasAIConsent: false, isReadOnly: false)
        #expect(dismissed == false)
        #expect(session.pendingDiscardAction == .followUp(.requestAIConsent))
        #expect(consentCalls == 0)

        _ = session.confirmPendingDiscard(.followUp(.requestAIConsent), hasAIConsent: false, isReadOnly: false)
        #expect(consentCalls == 1)
    }

    @Test
    func cancelDictationRequiresConfirmationAndPreservesTypedDraft() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "session-cancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "active.m4a")
        try Data("aac".utf8).write(to: fileURL)
        let recording = CompletedVoiceRecording(
            noteID: "active", fileURL: fileURL, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.4], createdAt: .now
        )
        let dictation = VoiceDictationController(audioDirectory: dir)
        let session = ReflectWithMeSession(
            bookID: "book-1",
            bookTitle: "Title",
            bookAuthor: "Author",
            syncCoordinator: nil,
            dictation: dictation,
            onRequestAIConsent: {},
            onUpgradeToPro: { _ in }
        )
        session.answerText = "Keep this text."

        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (release, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseCont.yield()
            releaseCont.finish()
        }
        let task = dictation.processCompletedRecording(
            recording,
            transcribe: { _, _ in
                startedCont.yield()
                startedCont.finish()
                for await _ in release { break }
                return .transcribed("Late", source: .onDevice)
            },
            onResult: { _ in }
        )
        for await _ in started { break }

        let dismissed = session.requestAction(.cancelDictation, hasAIConsent: true, isReadOnly: false)
        #expect(dismissed == false)
        #expect(session.pendingDiscardAction == .cancelDictation)

        let closeAfterCancel = session.confirmPendingDiscard(.cancelDictation, hasAIConsent: true, isReadOnly: false)
        #expect(closeAfterCancel == false)
        #expect(session.answerText == "Keep this text.")
        #expect(dictation.state == .idle)
        #expect(FileManager.default.fileExists(atPath: fileURL.path) == false)

        releaseCont.yield()
        releaseCont.finish()
        await task.value
    }

    @Test
    func guardsConsentReadOnlyTrimmedValidationAndNilCoordinatorSave() async {
        var consentCalls = 0
        let session = makeSession(onConsent: { consentCalls += 1 })

        await session.loadQuestionIfNeeded(hasAIConsent: false, isReadOnly: false)
        #expect(consentCalls == 1)

        await session.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: true)
        if case let .failed(msg) = session.loadState {
            #expect(msg.localizedStandardContains("read-only"))
        } else {
            Issue.record("Expected failed read-only state.")
        }

        // Exact 4000 scalars with outer whitespace are valid for Save.
        session.answerText = "  " + String(repeating: "a", count: ReflectAnswerValidator.maxAnswerScalars) + "  "
        #expect(session.canSaveAnswer(isReadOnly: false) == true)
        #expect(session.canSaveAnswer(isReadOnly: true) == false)

        // retryLoad without consent requests consent instead of starting a load.
        session.retryLoad(hasAIConsent: false, isReadOnly: false)
        #expect(consentCalls == 2)

        // startVoiceDictation without consent when cloud is needed stores inline error with follow-up.
        await session.startVoiceDictation(preferOnDevice: false, hasAIConsent: false, isReadOnly: false)
        #expect(session.inlineError?.followUp == .requestAIConsent)
        #expect(session.inlineError?.opensSettings == false)
    }

    @Test
    func saveAnswerWithoutCoordinatorRetainsDraftAndShowsError() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000999"
        let ctx = ModelContext(container)
        ctx.insert(LocalBook(id: bookID, title: "Book", author: "Author"))
        ctx.insert(
            LocalNote(id: "n1", userBookID: bookID, kind: .text, content: "Thought", transcriptionStatus: .ready)
        )
        try ctx.save()

        let session = ReflectWithMeSession(
            bookID: bookID,
            bookTitle: "Book",
            bookAuthor: "Author",
            syncCoordinator: nil,
            onRequestAIConsent: {},
            onUpgradeToPro: { _ in }
        )
        await session.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(
            session.loadState
                == .failed("The AI service is unavailable right now. Your notes stay saved on this device."))

        session.answerText = "Draft stays safe"
        let saved = await session.saveAnswer(isReadOnly: false)
        #expect(saved == false)
        #expect(session.answerText == "Draft stays safe")
    }
}
