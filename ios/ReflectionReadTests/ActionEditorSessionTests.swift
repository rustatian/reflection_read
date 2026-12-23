import Foundation
import Observation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

private actor ActionEditorStubAiClient: AiAPIClientProtocol {
    private(set) var transcribeCalls = 0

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
        []
    }

    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        throw .unavailable("unused")
    }

    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        throw .unavailable("unused")
    }

    func generateReflectQuestion(_ input: GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult
    {
        throw .unavailable("unused")
    }

    func suggestActionOptions(_ input: SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult {
        throw .unavailable("unused")
    }
}

@MainActor
struct ActionEditorSessionTests {
    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "action-editor-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    private func makeCoordinator(
        container: ModelContainer,
        aiClient: ActionEditorStubAiClient,
        tempDir: URL,
        defaults: UserDefaults,
        speechTranscriber: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared
    ) -> AppSyncCoordinator {
        AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            aiClient: aiClient,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-action-editor",
            syncPreferences: defaults,
            speechTranscriber: speechTranscriber,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
    }

    private func makeSession(
        dir: URL,
        bookID: String = "book-1",
        mode: ActionEditorSession.Mode = .create,
        initialText: String = "",
        syncCoordinator: AppSyncCoordinator? = nil,
        dictation: VoiceDictationController? = nil,
        onConsent: @escaping () -> Void = {},
        onUpgrade: @escaping (String?) -> Void = { _ in }
    ) -> ActionEditorSession {
        ActionEditorSession(
            bookID: bookID,
            bookTitle: "The Culture Code",
            bookAuthor: "Daniel Coyle",
            mode: mode,
            initialText: initialText,
            syncCoordinator: syncCoordinator,
            dictation: dictation ?? VoiceDictationController(audioDirectory: dir),
            onRequestAIConsent: onConsent,
            onUpgradeToPro: onUpgrade
        )
    }

    @Test
    func createsEditsAndRetainsDraftOnReadOnlyStoreFailure() async throws {
        let tempDir = try makeTempDirectory("action-save")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookID = "01950000-0000-7000-8000-000000000810"
        let memContainer = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = makeCoordinator(
            container: memContainer,
            aiClient: ActionEditorStubAiClient(),
            tempDir: tempDir,
            defaults: defaults
        )

        // Create validation bounds: blank, 500 exact, 501 rejected.
        let createSession = makeSession(dir: tempDir, bookID: bookID, syncCoordinator: coordinator)
        createSession.text = "   "
        #expect(createSession.canSave(isReadOnly: false) == false)
        createSession.text = String(repeating: "a", count: ActionOptionValidator.maxActionScalars)
        #expect(createSession.canSave(isReadOnly: false) == true)
        #expect(createSession.canSave(isReadOnly: true) == false)
        createSession.text = String(repeating: "a", count: ActionOptionValidator.maxActionScalars + 1)
        #expect(createSession.canSave(isReadOnly: false) == false)

        createSession.text = "  Ask everyone to write first.  "
        #expect(await createSession.save(isReadOnly: false) == true)

        let saved = try ModelContext(memContainer).fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(saved.count == 1)
        let createdAction = try #require(saved.first)
        #expect(createdAction.text == "Ask everyone to write first.")
        #expect(createdAction.confirmationState == .confirmed)

        // Editing a legacy needsReview action promotes it to confirmed.
        let legacyID = "01950000-0000-7000-8000-000000000811"
        let ctx = ModelContext(memContainer)
        ctx.insert(
            LocalReflectionAction(
                id: legacyID,
                userBookID: bookID,
                text: "Old draft",
                isCompleted: false,
                isUserEdited: false,
                confirmationState: .needsReview,
                sortOrder: 1,
                updatedAt: .now
            )
        )
        try ctx.save()

        let editSession = makeSession(
            dir: tempDir,
            bookID: bookID,
            mode: .edit(actionID: legacyID),
            initialText: "Old draft",
            syncCoordinator: coordinator
        )
        #expect(editSession.hasUnsavedWork == false)
        editSession.text = "Updated draft"
        #expect(editSession.hasUnsavedWork == true)
        #expect(await editSession.save(isReadOnly: false) == true)

        let updated = try #require(
            try ModelContext(memContainer).fetch(
                FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.id == legacyID })
            ).first
        )
        #expect(updated.text == "Updated draft")
        #expect(updated.confirmationState == .confirmed)

        // Read-only SwiftData store failure retains draft and shows inline error.
        let storeURL = tempDir.appending(path: "readonly-action.store")
        do {
            let seedContainer = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
            let seedCtx = ModelContext(seedContainer)
            seedCtx.insert(LocalBook(id: bookID, title: "Title", author: "Author"))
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
            aiClient: ActionEditorStubAiClient(),
            tempDir: tempDir,
            defaults: defaults
        )
        let failSession = makeSession(dir: tempDir, bookID: bookID, syncCoordinator: failCoordinator)
        failSession.text = "Keep my action draft."
        #expect(await failSession.save(isReadOnly: false) == false)
        #expect(failSession.text == "Keep my action draft.")
        #expect(failSession.inlineError?.message == "Could not save your action on this device. Try again.")
    }

    @Test(.timeLimit(.minutes(1)))
    func dictationAppendsSurfacesStopErrorChecksLiveAccessAndDeallocation() async throws {
        let tempDir = try makeTempDirectory("action-dictation")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var consentCalls = 0
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let aiClient = ActionEditorStubAiClient()
        let speech = SuspendingOnDeviceSpeech()
        defer { speech.release() }
        let recorder = StubVoiceDictationRecorder()
        let dictation = VoiceDictationController(recorder: recorder)
        let coordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: speech
        )
        let session = makeSession(
            dir: tempDir,
            syncCoordinator: coordinator,
            dictation: dictation,
            onConsent: { consentCalls += 1 }
        )

        // Append transcript with a single space and keep draft across consent error.
        session.handleDictationResult(.success("Pause before replying"))
        session.handleDictationResult(.success("at standup."))
        #expect(session.text == "Pause before replying at standup.")
        session.handleDictationResult(.failure(.api(.consentRequired)))
        #expect(consentCalls == 0)
        #expect(session.inlineError?.followUp == .requestAIConsent)
        #expect(session.requestAction(.followUp(.requestAIConsent)) == false)
        #expect(session.pendingDiscardAction == .followUp(.requestAIConsent))
        _ = session.confirmPendingDiscard(.followUp(.requestAIConsent))
        #expect(consentCalls == 1)

        // Stop failure surfaces dictation error into inlineError.
        await session.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        recorder.stopResult = nil
        recorder.errorMessage = "Recording was empty. Try recording again."
        session.stopVoiceDictation(isReadOnly: false)
        #expect(dictation.state == .idle)
        #expect(session.inlineError?.message == "Recording was empty. Try recording again.")

        // Revoking consent during suspended on-device speech blocks cloud fallback.
        let consentFile = tempDir.appending(path: "ae-consent.m4a")
        try Data("aac".utf8).write(to: consentFile)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-consent", fileURL: consentFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        recorder.errorMessage = nil
        await session.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.stopVoiceDictation(isReadOnly: false)
        await speech.waitUntilStarted()
        session.updateAccessState(hasAIConsent: false, isReadOnly: false)
        speech.release()
        try await waitUntilDictationIdle(dictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(
            session.inlineError?.message.localizedStandardContains("On-device speech recognition is unavailable")
                == true)

        // Releasing ActionEditorSession while external dictation remains retained blocks cloud fallback.
        let deallocSpeech = SuspendingOnDeviceSpeech()
        defer { deallocSpeech.release() }
        let deallocRecorder = StubVoiceDictationRecorder()
        let deallocDictation = VoiceDictationController(recorder: deallocRecorder)
        let deallocCoordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: deallocSpeech
        )
        let deallocFile = tempDir.appending(path: "ae-dealloc.m4a")
        try Data("aac".utf8).write(to: deallocFile)
        deallocRecorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-dealloc", fileURL: deallocFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        weak var weakSession: ActionEditorSession?
        do {
            let scopedSession = makeSession(
                dir: tempDir,
                syncCoordinator: deallocCoordinator,
                dictation: deallocDictation
            )
            weakSession = scopedSession
            await scopedSession.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
            try #require(deallocDictation.state == .recording)
            scopedSession.stopVoiceDictation(isReadOnly: false)
            await deallocSpeech.waitUntilStarted()
            withExtendedLifetime(scopedSession) {}
        }
        try #require(weakSession == nil)
        deallocSpeech.release()
        try await waitUntilDictationIdle(deallocDictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(FileManager.default.fileExists(atPath: deallocFile.path) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func discardPromptsDictationCancelTranscriptRaceAndHandleDisappear() async throws {
        let tempDir = try makeTempDirectory("action-discard")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let aiClient = ActionEditorStubAiClient()
        let speech = SuspendingOnDeviceSpeech()
        defer { speech.release() }
        let recorder = StubVoiceDictationRecorder()
        let dictation = VoiceDictationController(recorder: recorder)
        let coordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: speech
        )
        let session = makeSession(dir: tempDir, syncCoordinator: coordinator, dictation: dictation)

        // Clean close succeeds immediately without confirmation dialog.
        #expect(session.requestAction(.close) == true)
        #expect(session.pendingDiscardAction == nil)
        #expect(session.requestAction(.cancelDictation) == false)
        #expect(session.pendingDiscardAction == nil)

        // Modified text triggers close discard prompt.
        session.text = "Draft action"
        #expect(session.requestAction(.close) == false)
        #expect(session.pendingDiscardAction == .close)
        #expect(session.confirmPendingDiscard(.close) == true)
        #expect(session.pendingDiscardAction == nil)

        // Active recording disables Save, prompts cancelDictation, deletes file, and keeps typed text.
        let recFile = tempDir.appending(path: "ae-cancel-rec.m4a")
        try Data("aac".utf8).write(to: recFile)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-cancel-rec", fileURL: recFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        await session.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        #expect(session.hasUnsavedWork == true)
        #expect(session.canSave(isReadOnly: false) == false)
        #expect(session.requestAction(.cancelDictation) == false)
        #expect(session.pendingDiscardAction == .cancelDictation)
        #expect(session.confirmPendingDiscard(.cancelDictation) == false)
        #expect(dictation.state == .idle)
        #expect(session.text == "Draft action")
        #expect(session.inlineError == nil)

        // Cancelling during transcription and confirming after transcript arrives discards transcript.
        await session.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.stopVoiceDictation(isReadOnly: false)
        #expect(dictation.state == .transcribing)
        #expect(session.canSave(isReadOnly: false) == false)
        #expect(session.requestAction(.cancelDictation) == false)
        #expect(session.pendingDiscardAction == .cancelDictation)
        session.handleDictationResult(.success("spoken discard"))
        #expect(session.confirmPendingDiscard(.cancelDictation) == false)
        #expect(session.text == "Draft action")
        #expect(dictation.state == .idle)
        #expect(FileManager.default.fileExists(atPath: recFile.path) == false)

        // Dismissing cancel dialog with Keep recording preserves finished transcript.
        let keepFile = tempDir.appending(path: "ae-keep-rec.m4a")
        try Data("aac".utf8).write(to: keepFile)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-keep-rec", fileURL: keepFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        await session.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(dictation.state == .recording)
        session.stopVoiceDictation(isReadOnly: false)
        #expect(session.requestAction(.cancelDictation) == false)
        session.handleDictationResult(.success("spoken keep"))
        session.cancelPendingDiscard()
        #expect(session.pendingDiscardAction == nil)
        #expect(session.text == "Draft action spoken keep")
        dictation.cancel()

        // handleDisappear cancels active transcription and deletes temp audio file.
        let disappearSpeech = SuspendingOnDeviceSpeech()
        defer { disappearSpeech.release() }
        let disappearRecorder = StubVoiceDictationRecorder()
        let disappearDictation = VoiceDictationController(recorder: disappearRecorder)
        let disappearCoordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: disappearSpeech
        )
        let disappearSession = makeSession(
            dir: tempDir,
            syncCoordinator: disappearCoordinator,
            dictation: disappearDictation
        )
        let disappearFile = tempDir.appending(path: "ae-disappear.m4a")
        try Data("aac".utf8).write(to: disappearFile)
        disappearRecorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-disappear", fileURL: disappearFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        await disappearSession.startVoiceDictation(preferOnDevice: true, hasAIConsent: true, isReadOnly: false)
        try #require(disappearDictation.state == .recording)
        disappearSession.stopVoiceDictation(isReadOnly: false)
        await disappearSpeech.waitUntilStarted()
        disappearSession.handleDisappear()
        #expect(disappearDictation.state == .idle)
        #expect(FileManager.default.fileExists(atPath: disappearFile.path) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func guardsQuotaFollowUpReadOnlyLiveAccessAndNilCoordinator() async throws {
        let tempDir = try makeTempDirectory("action-guards")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var upgradeMessage: String?
        let nilSession = makeSession(dir: tempDir, syncCoordinator: nil, onUpgrade: { upgradeMessage = $0 })

        // Quota failure routes to upgradeToPro follow-up after discard confirmation.
        nilSession.text = "Keep draft"
        nilSession.handleDictationResult(
            .failure(.api(.resourceExhausted("monthly ai quota exceeded: monthly transcription quota reached")))
        )
        let expectedQuotaMessage = AppErrorMapper.message(
            for: APIError.resourceExhausted("monthly ai quota exceeded: monthly transcription quota reached"),
            context: .transcribeVoice
        )
        #expect(nilSession.inlineError?.followUp == .upgradeToPro(expectedQuotaMessage))
        #expect(nilSession.requestAction(.followUp(.upgradeToPro(expectedQuotaMessage))) == false)
        #expect(nilSession.confirmPendingDiscard(.followUp(.upgradeToPro(expectedQuotaMessage))) == false)
        #expect(upgradeMessage == expectedQuotaMessage)

        // Missing-consent cloud start sets requestAIConsent follow-up.
        await nilSession.startVoiceDictation(preferOnDevice: false, hasAIConsent: false, isReadOnly: false)
        #expect(nilSession.inlineError?.followUp == .requestAIConsent)

        // Nil coordinator surfaces unavailable errors for dictation and save.
        await nilSession.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: false)
        #expect(
            nilSession.inlineError?.message == "Transcription is unavailable right now. Type your action instead."
        )
        #expect(await nilSession.save(isReadOnly: false) == false)
        #expect(
            nilSession.inlineError?.message
                == AppErrorMapper.message(for: APIError.unavailable("Sync unavailable."), context: .saveAction)
        )

        // Read-only guards block dictation, stop, and save, including live updateAccessState.
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let aiClient = ActionEditorStubAiClient()
        let speech = SuspendingOnDeviceSpeech()
        defer { speech.release() }
        let recorder = StubVoiceDictationRecorder()
        let dictation = VoiceDictationController(recorder: recorder)
        let coordinator = makeCoordinator(
            container: container,
            aiClient: aiClient,
            tempDir: tempDir,
            defaults: defaults,
            speechTranscriber: speech
        )
        let roSession = makeSession(dir: tempDir, syncCoordinator: coordinator, dictation: dictation)
        roSession.text = "Blocked draft"
        await roSession.startVoiceDictation(preferOnDevice: false, hasAIConsent: true, isReadOnly: true)
        #expect(dictation.state == .idle)
        #expect(await roSession.save(isReadOnly: true) == false)

        // Live access state is respected by 1-arg startVoiceDictation and save(isReadOnly: false).
        roSession.updateAccessState(hasAIConsent: false, isReadOnly: false)
        await roSession.startVoiceDictation(preferOnDevice: false)
        #expect(dictation.state == .idle)
        #expect(roSession.inlineError?.followUp == .requestAIConsent)

        roSession.updateAccessState(hasAIConsent: true, isReadOnly: true)
        #expect(await roSession.save(isReadOnly: false) == false)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<LocalReflectionAction>()) == 0)

        // stopVoiceDictation ignores calls when read-only.
        roSession.updateAccessState(hasAIConsent: true, isReadOnly: false)
        let roFile = tempDir.appending(path: "ae-ro.m4a")
        try Data("aac".utf8).write(to: roFile)
        recorder.stopResult = CompletedVoiceRecording(
            noteID: "ae-ro", fileURL: roFile, durationSec: 2, sizeBytes: 3, waveformPeaks: [0.3],
            createdAt: .now
        )
        await roSession.startVoiceDictation(preferOnDevice: true)
        try #require(dictation.state == .recording)
        roSession.stopVoiceDictation(isReadOnly: true)
        #expect(dictation.state == .recording)

        // Flipping isReadOnly to true during suspended on-device speech blocks cloud fallback.
        roSession.stopVoiceDictation(isReadOnly: false)
        await speech.waitUntilStarted()
        roSession.updateAccessState(hasAIConsent: true, isReadOnly: true)
        speech.release()
        try await waitUntilDictationIdle(dictation)
        #expect(await aiClient.transcribeCalls == 0)
        #expect(roSession.inlineError?.message.localizedStandardContains("read-only") == true)
    }
}
