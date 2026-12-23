import Foundation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

private actor PossibilitiesStubAiClient: AiAPIClientProtocol {
    var result: Result<ActionOptionsResult, APIError>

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
        try result.get()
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
    func guardsReadOnlyConsentQuotaAndNilCoordinator() async throws {
        var consentCalls = 0
        var upgradeMessage: String?

        let nilSession = ActionPossibilitiesSession(
            bookID: "book-1",
            bookTitle: "Title",
            syncCoordinator: nil,
            onRequestAIConsent: { consentCalls += 1 },
            onUpgradeToPro: { upgradeMessage = $0 }
        )
        await nilSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: true)
        #expect(nilSession.loadState == .failed("This library is read-only right now."))

        let noCoordSession = ActionPossibilitiesSession(
            bookID: "book-1",
            bookTitle: "Title",
            syncCoordinator: nil,
            onRequestAIConsent: { consentCalls += 1 },
            onUpgradeToPro: { upgradeMessage = $0 }
        )
        await noCoordSession.loadOptionsIfNeeded(hasAIConsent: false, isReadOnly: false)
        #expect(consentCalls == 1)
        await noCoordSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(
            noCoordSession.loadState
                == .failed("The AI service is unavailable right now. You can still write your own action.")
        )

        let bookID = "01950000-0000-7000-8000-000000000802"
        let aiClient = PossibilitiesStubAiClient(
            result: .failure(.resourceExhausted("monthly ai quota exceeded: monthly action suggestion quota reached"))
        )
        let (coordinator, tempDir, defaults, suiteName) = try makeCoordinator(aiClient: aiClient, bookID: bookID)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let quotaSession = ActionPossibilitiesSession(
            bookID: bookID,
            bookTitle: "Title",
            syncCoordinator: coordinator,
            onRequestAIConsent: { consentCalls += 1 },
            onUpgradeToPro: { upgradeMessage = $0 }
        )
        await quotaSession.loadOptionsIfNeeded(hasAIConsent: true, isReadOnly: false)
        #expect(upgradeMessage?.localizedStandardContains("monthly action suggestion limit") == true)
    }
}
