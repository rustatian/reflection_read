import Foundation
import Observation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

private actor SessionStubAiClient: AiAPIClientProtocol {
    private(set) var transcribeCalls = 0
    private let questionResult: ReflectQuestionResult

    init(
        questionResult: ReflectQuestionResult = ReflectQuestionResult(
            question: "What stayed with you?",
            relatedNoteIDs: ["n1"]
        )
    ) {
        self.questionResult = questionResult
    }

    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        transcribeCalls += 1
        throw .unavailable("not expected")
    }

    func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult {
        throw .unavailable("unused")
    }

    func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String {
        throw .unavailable("unused")
    }

    func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
        throw .unavailable("unused")
    }

    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        throw .unavailable("unused")
    }

    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        throw .unavailable("unused")
    }

    func generateReflectQuestion(_ input: GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult
    {
        questionResult
    }

    func suggestActionOptions(_ input: SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult {
        throw .unavailable("unused")
    }
}

@MainActor
struct ReflectWithMeSessionTests {
    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "session-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    private func makeSession(
        dir: URL,
        bookID: String = "book-1",
        syncCoordinator: AppSyncCoordinator? = nil,
        dictation: VoiceDictationController? = nil,
        onConsent: @escaping () -> Void = {},
        onUpgrade: @escaping (String?) -> Void = { _ in }
    ) -> ReflectWithMeSession {
        ReflectWithMeSession(
            bookID: bookID,
            bookTitle: "The Culture Code",
            bookAuthor: "Daniel Coyle",
            syncCoordinator: syncCoordinator,
            dictation: dictation ?? VoiceDictationController(audioDirectory: dir),
            onRequestAIConsent: onConsent,
            onUpgradeToPro: onUpgrade
        )
    }

    private func makeCoordinator(
        container: ModelContainer,
        aiClient: SessionStubAiClient,
        tempDir: URL,
        defaults: UserDefaults,
        speechTranscriber: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared
    ) -> AppSyncCoordinator {
        AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            aiClient: aiClient,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-session-test",
            syncPreferences: defaults,
            speechTranscriber: speechTranscriber,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
    }

    private func waitUntilDictationIdle(_ dictation: VoiceDictationController) async throws {
        while dictation.state == .transcribing {
            try Task.checkCancellation()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            await withTaskCancellationHandler {
                withObservationTracking {
                    _ = dictation.state
                } onChange: {
                    continuation.finish()
                }
                if dictation.state != .transcribing || Task.isCancelled {
                    continuation.finish()
                }
                for await _ in stream { break }
            } onCancel: {
                continuation.finish()
            }
        }
    }

    private func prepareSuspendedFallback(
        noteID: String,
        fileName: String,
        container: ModelContainer,
        aiClient: SessionStubAiClient,
        tempDir: URL,
        defaults: UserDefaults
    ) throws -> (
        speech: SuspendingOnDeviceSpeech,
        dictation: VoiceDictationController,
        coordinator: AppSyncCoordinator,
        fileURL: URL
    ) {
        let speech = SuspendingOnDeviceSpeech()
        let recorder = StubVoiceDictationRecorder()
        let dictation = VoiceDictationController(recorder: recorder)
        let coordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: speech
        )
        let fileURL = tempDir.appending(path: fileName)
        try Data("aac".utf8).write(to: fileURL)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: noteID,
            fileURL: fileURL,
            durationSec: 2,
            sizeBytes: 3,
            waveformPeaks: [0.3],
            createdAt: .now
        )
        return (speech, dictation, coordinator, fileURL)
    }

    private func startStopAndAwaitSpeech(
        session: ReflectWithMeSession,
        dictation: VoiceDictationController,
        speech: SuspendingOnDeviceSpeech
    ) async throws {
        await session.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.stopVoiceDictation(isReadOnly: false)
        await speech.waitUntilStarted()
    }

    @Test
    func dictationConsentAndQuotaErrorsPreserveDraftWithoutClosingSheet() throws {
        let dir = try makeTempDirectory("session-quota")
        defer { try? FileManager.default.removeItem(at: dir) }

        var consentCalls = 0
        var upgradeCalls = 0
        let session = makeSession(
            dir: dir,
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
        let dir = try makeTempDirectory("session-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "active.m4a")
        try Data("aac".utf8).write(to: fileURL)
        let recording = CompletedVoiceRecording(
            noteID: "active", fileURL: fileURL, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.4], createdAt: .now
        )
        let dictation = VoiceDictationController(audioDirectory: dir)
        let session = makeSession(dir: dir, dictation: dictation)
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
    func guardsConsentReadOnlyAndTrimmedValidation() async throws {
        let dir = try makeTempDirectory("session-guards")
        defer { try? FileManager.default.removeItem(at: dir) }

        var consentCalls = 0
        let session = makeSession(dir: dir, onConsent: { consentCalls += 1 })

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
    func loadQuestionWithoutCoordinatorShowsUnavailableError() async throws {
        let dir = try makeTempDirectory("session-nil-coord")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeSession(dir: dir, syncCoordinator: nil)
        await session.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(
            session.loadState
                == .failed("The AI service is unavailable right now. Your notes stay saved on this device."))

        session.answerText = "Draft stays safe"
        let saved = await session.saveAnswer(isReadOnly: false)
        #expect(saved == false)
        #expect(session.answerText == "Draft stays safe")
    }

    @Test
    func saveAnswerPersistsOnSuccessAndReadOnlyStoreFailureRetainsDraft() async throws {
        let tempDir = try makeTempDirectory("session-save")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookID = "01950000-0000-7000-8000-000000000991"

        // Save success persists LocalReflectAnswer and suppresses dismissal on disappear.
        let memContainer = try ModelContainerFactory.makeInMemoryContainer()
        let memCtx = ModelContext(memContainer)
        memCtx.insert(LocalBook(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
        memCtx.insert(
            LocalNote(id: "n1", userBookID: bookID, kind: .text, content: "Thought", transcriptionStatus: .ready)
        )
        try memCtx.save()

        let successCoordinator = makeCoordinator(
            container: memContainer,
            aiClient: SessionStubAiClient(),
            tempDir: tempDir,
            defaults: defaults
        )
        let successSession = makeSession(dir: tempDir, bookID: bookID, syncCoordinator: successCoordinator)
        await successSession.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(successSession.loadState == .ready)

        successSession.answerText = "My real answer."
        let didSave = await successSession.saveAnswer(isReadOnly: false)
        #expect(didSave == true)
        successSession.handleDisappear()

        let savedAnswers = try ModelContext(memContainer).fetch(FetchDescriptor<LocalReflectAnswer>())
        #expect(savedAnswers.map(\.answer) == ["My real answer."])
        #expect(successCoordinator.dismissedReflectQuestions(for: bookID).isEmpty)

        // Save failure on a read-only SwiftData store retains the draft and surfaces an inline error.
        let storeURL = tempDir.appending(path: "readonly.store")
        do {
            let seedContainer = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
            let seedCtx = ModelContext(seedContainer)
            seedCtx.insert(LocalBook(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
            seedCtx.insert(
                LocalNote(id: "n1", userBookID: bookID, kind: .text, content: "Thought", transcriptionStatus: .ready)
            )
            try seedCtx.save()
        }
        let readOnlyConfig = ModelConfiguration(
            schema: ModelContainerFactory.schema,
            url: storeURL,
            allowsSave: false,
            cloudKitDatabase: .none
        )
        let readOnlyContainer = try ModelContainer(
            for: ModelContainerFactory.schema,
            migrationPlan: ReflectionReadMigrationPlan.self,
            configurations: [readOnlyConfig]
        )
        let failCoordinator = makeCoordinator(
            container: readOnlyContainer,
            aiClient: SessionStubAiClient(),
            tempDir: tempDir,
            defaults: defaults
        )
        let failSession = makeSession(dir: tempDir, bookID: bookID, syncCoordinator: failCoordinator)
        await failSession.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(failSession.loadState == .ready)

        failSession.answerText = "Draft stays safe."
        let failedSave = await failSession.saveAnswer(isReadOnly: false)
        #expect(failedSave == false)
        #expect(failSession.answerText == "Draft stays safe.")
        #expect(failSession.inlineError?.message == "Could not save your answer on this device. Try again.")
    }

    @Test
    func dictationAppendsTranscriptSurfacesStopErrorAndChecksLiveAccess() async throws {
        let tempDir = try makeTempDirectory("session-dictation")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = StubVoiceDictationRecorder()
        let dictation = VoiceDictationController(recorder: recorder)
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let aiClient = SessionStubAiClient()
        let coordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults
        )
        let session = makeSession(dir: tempDir, syncCoordinator: coordinator, dictation: dictation)

        // Transcript appending joins subsequent segments with a blank line.
        session.handleDictationResult(.success("First thought."))
        #expect(session.answerText == "First thought.")
        #expect(session.usedVoiceDictation == true)
        #expect(session.isEditing == true)
        #expect(session.inlineError == nil)

        session.handleDictationResult(.success("Second thought."))
        #expect(session.answerText == "First thought.\n\nSecond thought.")

        // Stop failure from recorder surfaces dictation error message into session.inlineError.
        await session.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        recorder.stopResult = nil
        recorder.errorMessage = "Recording was empty. Try recording again."
        session.stopVoiceDictation(isReadOnly: false)
        #expect(dictation.state == .idle)
        #expect(session.inlineError?.message == "Recording was empty. Try recording again.")

        // Revoking Cloud AI consent during recording blocks cloud upload when stopping.
        let consentFile = tempDir.appending(path: "consent.m4a")
        try Data("aac".utf8).write(to: consentFile)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: "consent", fileURL: consentFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3], createdAt: .now
        )
        recorder.errorMessage = nil
        await session.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.updateAccessState(hasAIConsent: false, isReadOnly: false)
        session.stopVoiceDictation(isReadOnly: false)
        try await waitUntilDictationIdle(session.dictation)
        #expect(session.dictation.state == .idle)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(session.inlineError?.followUp == .requestAIConsent)
        #expect(session.answerText == "First thought.\n\nSecond thought.")

        // Becoming read-only during recording blocks auto-finalize upload and removes file.
        let roFile = tempDir.appending(path: "readonly.m4a")
        try Data("aac".utf8).write(to: roFile)
        let roRecording = CompletedVoiceRecording(
            noteID: "ro", fileURL: roFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3], createdAt: .now
        )
        await session.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.updateAccessState(hasAIConsent: true, isReadOnly: true)
        recorder.onAutoFinalize?(roRecording)
        try await waitUntilDictationIdle(session.dictation)
        #expect(session.dictation.state == .idle)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(session.inlineError?.message == "This library is read-only right now.")
        #expect(FileManager.default.fileExists(atPath: roFile.path) == false)
    }

    @Test
    func readOnlyAnotherQuestionAndDisappearDismissalDeduplication() async throws {
        let tempDir = try makeTempDirectory("session-dismiss")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookID = "01950000-0000-7000-8000-000000000992"
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let ctx = ModelContext(container)
        ctx.insert(LocalBook(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
        ctx.insert(
            LocalNote(id: "n1", userBookID: bookID, kind: .text, content: "Thought", transcriptionStatus: .ready)
        )
        try ctx.save()

        let coordinator = makeCoordinator(
            container: container,
            aiClient: SessionStubAiClient(),
            tempDir: tempDir,
            defaults: defaults
        )
        let session = makeSession(dir: tempDir, bookID: bookID, syncCoordinator: coordinator)

        // Prior consent denial sets suppressDismissalRecord, which resets after a successful load.
        await session.loadQuestionIfNeeded(hasAIConsent: false, isReadOnly: false)
        await session.loadQuestionIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(session.loadState == .ready)

        session.answerText = "Draft stays safe"
        // Read-only blocks opening the discard dialog for Another question.
        #expect(session.requestAction(.anotherQuestion, hasAIConsent: true, isReadOnly: true) == false)
        #expect(session.pendingDiscardAction == nil)

        // Opening discard dialog while writable, then flipping read-only, retains draft on confirm.
        #expect(session.requestAction(.anotherQuestion, hasAIConsent: true, isReadOnly: false) == false)
        #expect(session.pendingDiscardAction == .anotherQuestion)
        #expect(session.confirmPendingDiscard(.anotherQuestion, hasAIConsent: true, isReadOnly: true) == false)
        #expect(session.answerText == "Draft stays safe")

        // Record another question between calls so a duplicate session write would reorder history.
        session.handleDisappear()
        coordinator.recordDismissedReflectQuestion("Other question?", for: bookID)
        session.handleDisappear()
        #expect(
            coordinator.dismissedReflectQuestions(for: bookID)
                == ["What stayed with you?", "Other question?"]
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func liveAccessChangeDuringOnDeviceSpeechBlocksCloudFallback() async throws {
        let tempDir = try makeTempDirectory("session-fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let aiClient = SessionStubAiClient()

        // Consent revoked while on-device speech is suspended blocks cloud fallback.
        let consentFixture = try prepareSuspendedFallback(
            noteID: "fc",
            fileName: "fallback-consent.m4a",
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults
        )
        defer { consentFixture.speech.release() }
        let consentSession = makeSession(
            dir: tempDir,
            syncCoordinator: consentFixture.coordinator,
            dictation: consentFixture.dictation
        )
        try await startStopAndAwaitSpeech(
            session: consentSession,
            dictation: consentFixture.dictation,
            speech: consentFixture.speech
        )
        consentSession.updateAccessState(hasAIConsent: false, isReadOnly: false)
        consentFixture.speech.release()
        try await waitUntilDictationIdle(consentFixture.dictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(
            consentSession.inlineError?.message.localizedStandardContains("On-device speech recognition is unavailable")
                == true)

        // Read-only enabled while on-device speech is suspended blocks cloud fallback.
        let roFixture = try prepareSuspendedFallback(
            noteID: "fro",
            fileName: "fallback-ro.m4a",
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults
        )
        defer { roFixture.speech.release() }
        let roSession = makeSession(
            dir: tempDir,
            syncCoordinator: roFixture.coordinator,
            dictation: roFixture.dictation
        )
        try await startStopAndAwaitSpeech(
            session: roSession,
            dictation: roFixture.dictation,
            speech: roFixture.speech
        )
        roSession.updateAccessState(hasAIConsent: true, isReadOnly: true)
        roFixture.speech.release()
        try await waitUntilDictationIdle(roFixture.dictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(roSession.inlineError?.message == "This library is read-only right now.")

        // Releasing ReflectWithMeSession while external dictation remains retained blocks cloud fallback.
        let deallocFixture = try prepareSuspendedFallback(
            noteID: "fdealloc",
            fileName: "fallback-dealloc.m4a",
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults
        )
        defer { deallocFixture.speech.release() }
        weak var weakSession: ReflectWithMeSession?
        do {
            let scopedSession = makeSession(
                dir: tempDir,
                syncCoordinator: deallocFixture.coordinator,
                dictation: deallocFixture.dictation
            )
            weakSession = scopedSession
            try await startStopAndAwaitSpeech(
                session: scopedSession,
                dictation: deallocFixture.dictation,
                speech: deallocFixture.speech
            )
            // Keep scopedSession alive until on-device speech starts, even in optimized builds.
            withExtendedLifetime(scopedSession) {}
        }
        try #require(weakSession == nil)
        deallocFixture.speech.release()
        try await waitUntilDictationIdle(deallocFixture.dictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(FileManager.default.fileExists(atPath: deallocFixture.fileURL.path) == false)
    }
}
