import Foundation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

private actor PossibilitiesStubAiClient: AiAPIClientProtocol {
    var result: Result<ActionOptionsResult, APIError>
    private(set) var suggestCalls = 0

    init(result: Result<ActionOptionsResult, APIError>) {
        self.result = result
    }

    func setResult(_ next: Result<ActionOptionsResult, APIError>) {
        result = next
    }

    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        throw .unavailable("unused")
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
        suggestCalls += 1
        return try result.get()
    }
}

@MainActor
struct ActionPossibilitiesSessionTests {
    private func makeCoordinator(
        aiClient: PossibilitiesStubAiClient,
        bookID: String
    ) throws -> (AppSyncCoordinator, URL, UserDefaults, String) {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let ctx = ModelContext(container)
        ctx.insert(LocalBook(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
        ctx.insert(
            LocalNote(
                id: "n1", userBookID: bookID, kind: .text, content: "Safe groups listen.", transcriptionStatus: .ready)
        )
        try ctx.save()

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "possibilities-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "possibilities-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            aiClient: aiClient,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-possibilities",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        return (coordinator, tempDir, defaults, suiteName)
    }

    @Test
    func loadsOptionsHandlesInsufficientNotesAndRetriesAfterFailure() async throws {
        let bookID = "01950000-0000-7000-8000-000000000801"
        let aiClient = PossibilitiesStubAiClient(result: .failure(.unavailable("offline")))
        let (coordinator, tempDir, defaults, suiteName) = try makeCoordinator(aiClient: aiClient, bookID: bookID)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let session = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "The Culture Code",
            syncCoordinator: coordinator,
            onRequestAIConsent: {},
            onUpgradeToPro: { _ in }
        )

        await session.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        if case let .failed(msg) = session.loadState {
            #expect(msg.localizedStandardContains("still write your own action"))
        } else {
            Issue.record("Expected failed state.")
        }

        await aiClient.setResult(.success(ActionOptionsResult(options: ["Try silent writing."])))
        session.retryLoad(hasAIConsent: true, isReadOnly: false)
        #expect(session.loadTrigger == 1)
        await session.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(session.loadState == .ready(["Try silent writing."]))
        #expect(await aiClient.suggestCalls == 2)

        // Calling loadOptionsIfNeeded again after ready is a no-op.
        await session.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(await aiClient.suggestCalls == 2)

        let insufficientClient = PossibilitiesStubAiClient(
            result: .success(ActionOptionsResult(options: [], insufficientNotes: true))
        )
        let (insCoord, insDir, insDefaults, insSuite) = try makeCoordinator(
            aiClient: insufficientClient,
            bookID: bookID
        )
        defer {
            try? FileManager.default.removeItem(at: insDir)
            insDefaults.removePersistentDomain(forName: insSuite)
        }
        let insSession = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "The Culture Code",
            syncCoordinator: insCoord,
            onRequestAIConsent: {},
            onUpgradeToPro: { _ in }
        )
        await insSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(insSession.loadState == .insufficientNotes)
    }

    @Test
    func guardsReadOnlyConsentQuotaCancellationRetryAndNilCoordinator() async throws {
        var readOnlyConsentCalls = 0
        var readOnlyUpgrade: String?
        let nilSession = ActionPossibilitiesSession(
            bookID: "book-1",
            bookTitle: "Title",
            syncCoordinator: nil,
            onRequestAIConsent: { readOnlyConsentCalls += 1 },
            onUpgradeToPro: { readOnlyUpgrade = $0 }
        )
        await nilSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: true)
        #expect(nilSession.loadState == .failed("This library is read-only right now."))
        #expect(readOnlyConsentCalls == 0)
        #expect(readOnlyUpgrade == nil)

        var noCoordConsentCalls = 0
        var noCoordUpgrade: String?
        let noCoordSession = ActionPossibilitiesSession(
            bookID: "book-1",
            bookTitle: "Title",
            syncCoordinator: nil,
            onRequestAIConsent: { noCoordConsentCalls += 1 },
            onUpgradeToPro: { noCoordUpgrade = $0 }
        )
        await noCoordSession.loadOptionsIfNeeded(hasAIConsent: false, isReadOnly: false)
        #expect(noCoordConsentCalls == 1)
        await noCoordSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(
            noCoordSession.loadState
                == .failed(
                    AppErrorMapper.message(
                        for: APIError.unavailable("AI unavailable."), context: .suggestActionOptions)
                )
        )
        #expect(noCoordUpgrade == nil)

        // retryLoad blocks read-only and missing-consent calls without incrementing loadTrigger.
        noCoordSession.retryLoad(hasAIConsent: true, isReadOnly: true)
        #expect(noCoordSession.loadTrigger == 0)
        noCoordSession.retryLoad(hasAIConsent: false, isReadOnly: false)
        #expect(noCoordSession.loadTrigger == 0)
        #expect(noCoordConsentCalls == 2)

        let bookID = "01950000-0000-7000-8000-000000000802"
        var quotaConsentCalls = 0
        var quotaUpgradeMessage: String?
        let quotaClient = PossibilitiesStubAiClient(
            result: .failure(.resourceExhausted("monthly ai quota exceeded: monthly action suggestion quota reached"))
        )
        let (quotaCoord, quotaDir, quotaDefaults, quotaSuite) = try makeCoordinator(
            aiClient: quotaClient, bookID: bookID
        )
        defer {
            try? FileManager.default.removeItem(at: quotaDir)
            quotaDefaults.removePersistentDomain(forName: quotaSuite)
        }
        let quotaSession = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "Title",
            syncCoordinator: quotaCoord,
            onRequestAIConsent: { quotaConsentCalls += 1 },
            onUpgradeToPro: { quotaUpgradeMessage = $0 }
        )
        await quotaSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(quotaSession.loadState == .loading)
        #expect(quotaConsentCalls == 0)
        #expect(quotaUpgradeMessage?.localizedStandardContains("monthly action suggestion limit") == true)

        // Server consentRequired invokes consent callback and leaves loadState loading.
        var serverConsentCalls = 0
        var serverConsentUpgrade: String?
        let consentClient = PossibilitiesStubAiClient(result: .failure(.consentRequired))
        let (consentCoord, consentDir, consentDefaults, consentSuite) = try makeCoordinator(
            aiClient: consentClient, bookID: bookID
        )
        defer {
            try? FileManager.default.removeItem(at: consentDir)
            consentDefaults.removePersistentDomain(forName: consentSuite)
        }
        let consentSession = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "Title",
            syncCoordinator: consentCoord,
            onRequestAIConsent: { serverConsentCalls += 1 },
            onUpgradeToPro: { serverConsentUpgrade = $0 }
        )
        await consentSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(consentSession.loadState == .loading)
        #expect(serverConsentCalls == 1)
        #expect(serverConsentUpgrade == nil)

        // Cancellation leaves loadState loading and triggers neither callback.
        var cancelConsentCalls = 0
        var cancelUpgrade: String?
        let cancelClient = PossibilitiesStubAiClient(result: .failure(.cancelled))
        let (cancelCoord, cancelDir, cancelDefaults, cancelSuite) = try makeCoordinator(
            aiClient: cancelClient, bookID: bookID
        )
        defer {
            try? FileManager.default.removeItem(at: cancelDir)
            cancelDefaults.removePersistentDomain(forName: cancelSuite)
        }
        let cancelSession = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "Title",
            syncCoordinator: cancelCoord,
            onRequestAIConsent: { cancelConsentCalls += 1 },
            onUpgradeToPro: { cancelUpgrade = $0 }
        )
        await cancelSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(cancelSession.loadState == .loading)
        #expect(cancelConsentCalls == 0)
        #expect(cancelUpgrade == nil)
    }
}
