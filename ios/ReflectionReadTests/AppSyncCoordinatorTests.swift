import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
import UIKit
@testable import ReflectionRead

@MainActor
struct AppSyncCoordinatorTests {
    private static let testUserID = "01950000-0000-7000-8000-000000000001"
    private static let testMasterKey = Data((0..<32).map(UInt8.init))

    @Test
    func syncNowWipesLocalStoreWhenUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: "01950000-0000-7000-8000-000000000901", title: "Private Book", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let coverStore = BookCoverFileStore(baseDirectory: tempDir)
        let savedCover = try coverStore.saveCustomCover(bookID: "01950000-0000-7000-8000-000000000901", jpegData: Data([0xFF, 0xD8]))

        let keyStore = StaticTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: coverStore,
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        await coordinator.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(FileManager.default.fileExists(atPath: savedCover.path) == false)
    }

    @Test
    func syncNowUnauthenticatedInvokesSessionResetAndWipesStore() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: "01950000-0000-7000-8000-000000000902", title: "Private Book", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-reset-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tokenStore = AppTestTokenStore(
            initialTokens: AuthTokens(
                accessToken: "jwt-access",
                refreshToken: "refresh-token",
                accessTokenExpiresAt: Date(timeIntervalSince1970: 1_800_000_900)
            )
        )
        let authClient = AppMockAuthClient()
        let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
        let keyStore = StaticTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        let profile = ReaderProfile(id: Self.testUserID)
        let sessionStore = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            initialState: .signedIn(profile),
            onClearLocalData: {
                await coordinator.wipeLocalData()
            }
        )
        coordinator.onUnauthenticated = { [weak sessionStore] in
            await sessionStore?.handleUnauthenticatedSession()
        }

        await coordinator.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(sessionStore.state == .signedOut)
    }

    @Test
    func generateBookReflectionCallsStatelessAiServiceAndPersistsReflectionLocally() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000911"
        let noteID = "01950000-0000-7000-8000-000000000912"
        let recorder = RecordingSyncAndAiClient()

        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Olga", roleHeadline: "People Leader"))
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport", skillNames: ["Focus"]))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: "Deep focus creates value.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-reflect-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let reflectionID = try await coordinator.generateBookReflection(userBookID: bookID)

        let capturedInput = try #require(await recorder.lastReflectionInput)
        #expect(capturedInput.bookTitle == "Deep Work")
        #expect(capturedInput.profile.displayName == "Olga")
        #expect(capturedInput.notes.map(\.content) == ["Deep focus creates value."])

        let readContext = ModelContext(container)
        let savedReflections = try readContext.fetch(FetchDescriptor<LocalReflection>())
        let saved = try #require(savedReflections.first(where: { $0.id == reflectionID }))
        #expect(saved.whatStayed == "Focus compounds.")
        #expect(saved.status == .ready)

        let savedActions = try readContext.fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(savedActions.map(\.text) == ["Block 90 minutes each morning"])
    }

    @Test
    func applyAccountMetadataUpdatesConsentWithoutOverwritingEncryptedIdentityFields() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalReaderProfile(
                id: Self.testUserID,
                displayName: "Olga",
                roleHeadline: "HR Leader",
                bio: "Non-fiction reader",
                focusSkillNames: ["Leadership"]
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-meta-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: RecordingSyncAndAiClient(),
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let consented = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        await coordinator.applyAccountMetadata(consented)
        let revoked = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: nil
        )
        await coordinator.applyAccountMetadata(revoked)

        let readContext = ModelContext(container)
        let stored = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(stored.aiConsentAt == nil)
        #expect(stored.displayName == "Olga")
        #expect(stored.roleHeadline == "HR Leader")
        #expect(stored.focusSkillNames == ["Leadership"])
    }

    @Test
    func syncNowPropagatesRemoteProfileUpdatesViaOnProfileSynced() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-profile-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteRevokedProfile = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: nil
        )
        let recorder = RecordingSyncAndAiClient(pulledProfile: remoteRevokedProfile)
        let keyStore = StaticTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        var receivedProfile: ReaderProfile?
        coordinator.onProfileSynced = { profile in
            receivedProfile = profile
        }

        await coordinator.syncNow(ignoreBackoff: true)

        #expect(receivedProfile == remoteRevokedProfile)
    }

    @Test
    func syncNowRefreshesAccountQuotasViaGetMeWhenVaultIsAbsent() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-free-me-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let freeProfile = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: Date(timeIntervalSince1970: 1_800_000_000),
            entitlement: EntitlementInfo(tier: .free, status: .active),
            quota: QuotaInfo(
                voiceMinutesUsed: 2.5,
                voiceMinutesLimit: 5,
                reflectionsUsed: 1,
                reflectionsLimit: 2,
                insightsUsed: 1,
                insightsLimit: 2
            )
        )
        let recorder = RecordingSyncAndAiClient(pulledProfile: freeProfile)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            vaultKeyStore: nil,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        var receivedProfile: ReaderProfile?
        coordinator.onProfileSynced = { profile in
            receivedProfile = profile
        }

        await coordinator.syncNow(ignoreBackoff: true)

        #expect(receivedProfile == freeProfile)
        #expect(await recorder.calls == ["GetMe"])

        let readContext = ModelContext(container)
        let storedProfile = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(storedProfile.voiceMinutesUsed == 2.5)
        #expect(storedProfile.voiceMinutesLimit == 5)
        #expect(storedProfile.reflectionsUsed == 1)
        #expect(storedProfile.reflectionsLimit == 2)
        #expect(storedProfile.insightsUsed == 1)
        #expect(storedProfile.insightsLimit == 2)
    }

    @Test
    func syncNowSkipsWhenSignedOutWithoutCallingGetMeOrUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-signedout-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var unauthenticatedCalls = 0
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
            vaultKeyStore: nil,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        coordinator.onUnauthenticated = {
            unauthenticatedCalls += 1
        }

        coordinator.setActiveUserID(nil)
        await coordinator.syncNow(ignoreBackoff: true)

        #expect(unauthenticatedCalls == 0)
    }

    @Test
    func updateBookProgressUpdatesInsightsPagesReadAndGenerateInsightInput() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000951"
        let now = Date()
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: now)

        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(
                id: bookID,
                title: "Give and Take",
                author: "Adam Grant",
                pageCount: 336,
                currentPage: 0,
                progressPercent: 0,
                status: .reading,
                startedAt: now,
                createdAt: now,
                updatedAt: now
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-pages-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let initialBooks = try container.mainContext.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        let initialOverview = InsightsLocalCalculator.compute(
            books: initialBooks,
            actions: [],
            snapshot: nil,
            period: .year,
            year: currentYear,
            now: now,
            calendar: calendar
        )
        #expect(initialOverview.totals.pages == 0)
        #expect(initialOverview.totals.books == 0)

        try await coordinator.updateBook(UpdateBookMutation(id: bookID, currentPage: 214, status: .reading))

        let updatedBooks = try container.mainContext.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        let updatedBook = try #require(updatedBooks.first(where: { $0.id == bookID }))
        #expect(updatedBook.currentPage == 214)

        let updatedOverview = InsightsLocalCalculator.compute(
            books: updatedBooks,
            actions: [],
            snapshot: nil,
            period: .year,
            year: currentYear,
            now: now,
            calendar: calendar
        )
        #expect(updatedOverview.totals.pages == 214)
        #expect(updatedOverview.totals.books == 0)

        _ = try await coordinator.refreshInsights(period: .year)
        let capturedInput = try #require(await recorder.lastInsightInput)
        #expect(capturedInput.pagesRead == 214)
        #expect(capturedInput.booksRead == 0)
    }

    @Test
    func scheduleNoteSummaryPersistsDerivedSummaryWithoutModifyingOriginalContent() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000961"
        let noteID = "01950000-0000-7000-8000-000000000962"
        let originalTranscript = "I was reflecting on how generosity can be a strength, yet burnout happens without boundaries."
        let earlierTime = Date().addingTimeInterval(-300)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .voice,
                content: originalTranscript,
                transcriptionStatus: .ready,
                createdAt: earlierTime,
                updatedAt: earlierTime,
                contentUpdatedAt: earlierTime
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-summary-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ in
            "Giving without boundaries can lead to burnout."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: originalTranscript,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let captured = try #require(await recorder.lastSummarizeInput)
        #expect(captured.content == originalTranscript)
        #expect(captured.bookTitle == "Give and Take")

        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == originalTranscript)
        #expect(storedNote.aiSummary == "Giving without boundaries can lead to burnout.")
        #expect(storedNote.effectiveContentUpdatedAt == earlierTime)
        #expect(storedNote.updatedAt > earlierTime)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) >= 1)
    }

    @Test
    func scheduleNoteSummaryDropsStaleSummaryWhenNoteEditedInFlight() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000971"
        let noteID = "01950000-0000-7000-8000-000000000972"
        let oldContent = "Initial thought before edit."
        let editedContent = "Updated thought after edit."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: oldContent,
                aiSummary: "Initial summary.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let recorder = RecordingSyncAndAiClient { _ in
            enteredContinuation.yield()
            enteredContinuation.finish()
            for await _ in releaseStream {
                break
            }
            return "Stale summary for old content."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let summaryTask = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: oldContent,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        for await _ in enteredStream {
            break
        }

        try await coordinator.updateNote(noteID: noteID, content: editedContent)
        releaseContinuation.yield()
        releaseContinuation.finish()
        await summaryTask.value

        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == editedContent)
        #expect(storedNote.aiSummary == nil)
        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
    }

    @Test
    func scheduleNoteSummaryFailsSoftlyWhenServiceUnavailable() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000981"
        let noteID = "01950000-0000-7000-8000-000000000982"
        let content = "Keep original note untouched when AI fails."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-fail-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ throws(APIError) in
            throw .unavailable("Offline")
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == content)
        #expect(storedNote.aiSummary == nil)
    }

    struct ManualSummaryErrorCase: Sendable {
        let name: String
        let error: APIError
        let expectMonthlyQuotaExceeded: Bool
    }

    @Test(arguments: [
        ManualSummaryErrorCase(
            name: "monthly quota exceeded",
            error: .resourceExhausted("monthly note summary quota reached"),
            expectMonthlyQuotaExceeded: true
        ),
        ManualSummaryErrorCase(
            name: "transient service unavailable",
            error: .unavailable("Service unavailable"),
            expectMonthlyQuotaExceeded: false
        ),
    ])
    func scheduleNoteSummaryDeliversErrorToManualCallback(_ testCase: ManualSummaryErrorCase) async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000991"
        let noteID = "01950000-0000-7000-8000-000000000992"
        let content = "Short thoughts stay sharper when reviewed later."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-callback-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ throws(APIError) in
            throw testCase.error
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let capturedErrors = Mutex<[APIError]>([])
        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Deep Work",
            bookAuthor: "Cal Newport"
        ) { error in
            capturedErrors.withLock { $0.append(error) }
        }
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let receivedError = try #require(capturedErrors.withLock { $0.first })
        #expect(receivedError == testCase.error)
        #expect(receivedError.isMonthlyQuotaExceeded == testCase.expectMonthlyQuotaExceeded)
    }

    @Test
    func deleteNoteCancelsInFlightNoteSummaryAndDropsResult() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009a1"
        let noteID = "01950000-0000-7000-8000-0000000009a2"
        let content = "Temporary note deleted while summarizing."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-delete-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let recorder = RecordingSyncAndAiClient { _ in
            enteredContinuation.yield()
            enteredContinuation.finish()
            for await _ in releaseStream {
                break
            }
            return "Should never persist."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let callbackCalled = Mutex(false)
        let summaryTask = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Deep Work",
            bookAuthor: "Cal Newport"
        ) { _ in
            callbackCalled.withLock { $0 = true }
        }
        for await _ in enteredStream {
            break
        }

        try await coordinator.deleteNote(noteID: noteID)
        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)

        releaseContinuation.yield()
        releaseContinuation.finish()
        await summaryTask.value

        #expect(callbackCalled.withLock { $0 } == false)
        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.deletedAt != nil)
        #expect(storedNote.aiSummary == nil)
    }

    @Test
    func quoteCreateUpdateDeleteAndWipePersistOfflineAndEnqueueOutbox() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009b1"
        let quoteID = "01950000-0000-7000-8000-0000000009b2"

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-quote-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let createdID = try await coordinator.createQuote(
            CreateQuoteMutation(
                id: quoteID,
                userBookID: bookID,
                text: "Generosity creates value.",
                location: "p. 112",
                note: "Initial note"
            )
        )
        #expect(createdID == quoteID)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) >= 1)

        var storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID })).first
        )
        #expect(storedQuote.text == "Generosity creates value.")
        #expect(storedQuote.location == "p. 112")
        #expect(storedQuote.note == "Initial note")

        try await coordinator.updateQuote(
            UpdateQuoteMutation(
                id: quoteID,
                text: "Generosity creates value not only for others, but also for ourselves.",
                location: "p. 113",
                note: nil
            )
        )
        storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID })).first
        )
        #expect(storedQuote.text == "Generosity creates value not only for others, but also for ourselves.")
        #expect(storedQuote.location == "p. 113")
        #expect(storedQuote.note == nil)

        try await coordinator.deleteQuote(quoteID: quoteID)
        storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID })).first
        )
        #expect(storedQuote.deletedAt != nil)

        await coordinator.wipeLocalData()
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalQuote>()) == 0)
    }

    @Test
    func askBookNotesScopesToBookExcludesEmptyAndDeletedAndWritesNoOutbox() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let targetBookID = "01950000-0000-7000-8000-0000000009c1"
        let otherBookID = "01950000-0000-7000-8000-0000000009c2"
        let noteOlderID = "01950000-0000-7000-8000-0000000009d1"
        let noteNewerID = "01950000-0000-7000-8000-0000000009d2"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: targetBookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(LocalBook(id: otherBookID, title: "Other Book", author: "Other Author"))
        seedContext.insert(
            LocalNote(
                id: noteNewerID,
                userBookID: targetBookID,
                kind: .voice,
                content: "Boundaries protect givers from burnout.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(120)
            )
        )
        seedContext.insert(
            LocalNote(
                id: noteOlderID,
                userBookID: targetBookID,
                kind: .text,
                content: "Strategic giving beats transactional matching.",
                transcriptionStatus: .ready,
                createdAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d3",
                userBookID: targetBookID,
                kind: .text,
                content: "   \n ",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(180)
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d4",
                userBookID: targetBookID,
                kind: .text,
                content: "Deleted note should stay excluded.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(240),
                deletedAt: baseDate.addingTimeInterval(300)
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d5",
                userBookID: otherBookID,
                kind: .text,
                content: "Secret note from another book.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(60)
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-ask-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let result = try await coordinator.askBookNotes(
            userBookID: targetBookID,
            question: "  What did I say about boundaries?  ",
            history: [StatelessChatTurnInput(role: .user, content: "Main theme?")]
        )

        #expect(result.answer == "Your notes emphasize healthy boundaries for sustainable giving.")
        #expect(result.relatedNoteIDs == [noteNewerID])
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 0)

        let sentInput = try #require(await recorder.lastAskNotesInput)
        #expect(sentInput.bookTitle == "Give and Take")
        #expect(sentInput.bookAuthor == "Adam Grant")
        #expect(sentInput.question == "What did I say about boundaries?")
        #expect(sentInput.notes.map(\.id) == [noteOlderID, noteNewerID])
        #expect(sentInput.history == [StatelessChatTurnInput(role: .user, content: "Main theme?")])
    }

    @Test
    func askBookNotesRejectsInvalidQuestionsMissingBooksAndEmptyNotes() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let activeBookID = "01950000-0000-7000-8000-0000000009e1"
        let deletedBookID = "01950000-0000-7000-8000-0000000009e2"
        let missingBookID = "01950000-0000-7000-8000-0000000009e3"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: activeBookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(LocalBook(id: deletedBookID, title: "Deleted Book", author: "Author", deletedAt: baseDate))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f1",
                userBookID: activeBookID,
                kind: .text,
                content: "   \n ",
                transcriptionStatus: .ready,
                createdAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f2",
                userBookID: activeBookID,
                kind: .text,
                content: "Deleted note should not count.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(60),
                deletedAt: baseDate.addingTimeInterval(120)
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-ask-err-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        await #expect(throws: APIError.invalidArgument(AskMyNotesValidation.ValidationError.emptyQuestion.localizedDescription)) {
            _ = try await coordinator.askBookNotes(userBookID: activeBookID, question: " \n ", history: [])
        }
        await #expect(throws: APIError.invalidArgument(
            AskMyNotesValidation.ValidationError.questionTooLong(max: AskMyNotesValidation.maxQuestionLength).localizedDescription
        )) {
            _ = try await coordinator.askBookNotes(
                userBookID: activeBookID,
                question: String(repeating: "q", count: AskMyNotesValidation.maxQuestionLength + 1),
                history: []
            )
        }
        await #expect(throws: APIError.notFound("Book not found locally.")) {
            _ = try await coordinator.askBookNotes(userBookID: missingBookID, question: "Main idea?", history: [])
        }
        await #expect(throws: APIError.notFound("Book not found locally.")) {
            _ = try await coordinator.askBookNotes(userBookID: deletedBookID, question: "Main idea?", history: [])
        }
        await #expect(throws: APIError.failedPrecondition("Add at least one note before asking questions.")) {
            _ = try await coordinator.askBookNotes(userBookID: activeBookID, question: "Main idea?", history: [])
        }
        #expect(await recorder.calls.isEmpty)
    }

    @Test
    func askBookNotesWipesLocalStoreWhenUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009e9"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f9",
                userBookID: bookID,
                kind: .text,
                content: "Protected time sustains generosity.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-ask-unauth-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient(
            askNotesHandler: { _ throws(APIError) in
                throw .unauthenticated
            }
        )
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        await #expect(throws: APIError.unauthenticated) {
            _ = try await coordinator.askBookNotes(userBookID: bookID, question: "What helps sustainability?", history: [])
        }

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalNote>()) == 0)
    }

    @Test
    func downloadCustomCoverAndAvatarOverwriteFilesAndInvalidateCoverCache() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let overwriteBookID = "01950000-0000-7000-8000-000000000aa1"
        let freshBookID = "01950000-0000-7000-8000-000000000aa2"
        let coverBlobID = "01950000-0000-7000-8000-000000000ab1"
        let freshCoverBlobID = "01950000-0000-7000-8000-000000000ab2"
        let avatarBlobID = "01950000-0000-7000-8000-000000000ab3"

        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Ada"))
        seedContext.insert(LocalBook(id: overwriteBookID, title: "Book One", author: "Author"))
        seedContext.insert(LocalBook(id: freshBookID, title: "Book Two", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-blob-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverStore = BookCoverFileStore(baseDirectory: tempDir)
        let redJPEG = try makeSolidJPEGData(width: 400, height: 600, color: .red)
        let blueJPEG = try makeSolidJPEGData(width: 400, height: 600, color: .blue)

        let existingCoverURL = try coverStore.saveCustomCover(bookID: overwriteBookID, jpegData: redJPEG)
        let existingAvatarURL = try coverStore.saveAvatar(userID: Self.testUserID, jpegData: redJPEG)

        let cachedCoverBefore = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        _ = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 420)
        )
        let cachedAvatarBefore = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingAvatarURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(dominantColorChannel(of: cachedCoverBefore) == .red)
        #expect(dominantColorChannel(of: cachedAvatarBefore) == .red)
        #expect(coverStore.cachedCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
        #expect(coverStore.cachedCoverImage(localPath: existingAvatarURL.path, remoteURL: nil, maxPixelSize: 162) != nil)

        let sourcePlainURL = tempDir.appending(path: "blue-plain.jpg")
        try blueJPEG.write(to: sourcePlainURL)

        let encCoverURL = tempDir.appending(path: "enc-cover.bin")
        let encFreshCoverURL = tempDir.appending(path: "enc-fresh-cover.bin")
        let encAvatarURL = tempDir.appending(path: "enc-avatar.bin")
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encCoverURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: coverBlobID
        )
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encFreshCoverURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: freshCoverBlobID
        )
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encAvatarURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: avatarBlobID
        )

        let encryptedFilesByURL: [URL: URL] = [
            URL(string: "https://storage.example.invalid/\(coverBlobID)")!: encCoverURL,
            URL(string: "https://storage.example.invalid/\(freshCoverBlobID)")!: encFreshCoverURL,
            URL(string: "https://storage.example.invalid/\(avatarBlobID)")!: encAvatarURL,
        ]
        let apiClient = StubBlobDownloadAPIClient { blobID in
            SignedBlobDownloadURL(
                downloadURL: URL(string: "https://storage.example.invalid/\(blobID)")!,
                expiresAt: Date().addingTimeInterval(300)
            )
        }
        let mediaClient = StubBlobMediaClient(encryptedFilesByURL: encryptedFilesByURL)
        let keyStore = StaticTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: coverStore,
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let overwrittenCoverURL = try await coordinator.downloadCustomCover(bookID: overwriteBookID, blobID: coverBlobID)
        #expect(overwrittenCoverURL.standardizedFileURL == existingCoverURL.standardizedFileURL)
        #expect(coverStore.cachedCoverImage(localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(coverStore.cachedCoverImage(localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 420) == nil)
        let updatedCover = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(dominantColorChannel(of: updatedCover) == .blue)

        let overwrittenAvatarURL = try await coordinator.downloadAvatar(userID: Self.testUserID, blobID: avatarBlobID)
        #expect(overwrittenAvatarURL.standardizedFileURL == existingAvatarURL.standardizedFileURL)
        #expect(coverStore.cachedCoverImage(localPath: overwrittenAvatarURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        let updatedAvatar = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: overwrittenAvatarURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(dominantColorChannel(of: updatedAvatar) == .blue)

        let freshCoverURL = try await coordinator.downloadCustomCover(bookID: freshBookID, blobID: freshCoverBlobID)
        let freshCover = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: freshCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(dominantColorChannel(of: freshCover) == .blue)

        let readContext = ModelContext(container)
        let storedFreshBook = try #require(
            try readContext.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == freshBookID })).first
        )
        #expect(storedFreshBook.customCoverLocalPath == freshCoverURL.path)
    }

    private func makeSolidJPEGData(width: Int, height: Int, color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try #require(image.jpegData(compressionQuality: 0.9))
    }

    private enum ColorChannel {
        case red
        case blue
        case other
    }

    private func dominantColorChannel(of image: UIImage) -> ColorChannel {
        guard let cgImage = image.cgImage else { return .other }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .other
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = pixel[0]
        let b = pixel[2]
        if r > 200 && b < 60 { return .red }
        if b > 200 && r < 60 { return .blue }
        return .other
    }
}

private struct StubBlobDownloadAPIClient: APIClientProtocol {
    let downloadURLHandler: @Sendable (String) async throws(APIError) -> SignedBlobDownloadURL

    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO { throw .unavailable("unused") }
    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO { throw .unavailable("unused") }
    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL {
        try await downloadURLHandler(blobID)
    }
    func deleteBlob(blobID: String) async throws(APIError) {}
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { [] }
    func getMe() async throws(APIError) -> ReaderProfile { throw .unavailable("unused") }
    func deleteMe() async throws(APIError) {}
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("unused") }
}

private struct StubBlobMediaClient: MediaTransferClientProtocol {
    let encryptedFilesByURL: [URL: URL]

    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        guard let sourceURL = encryptedFilesByURL[remoteURL] else {
            throw .notFound("Missing encrypted stub blob")
        }
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
            try data.write(to: destinationURL, options: .atomic)
        } catch {
            throw .mediaTransferFailed(500)
        }
    }
}

private struct StaticTestVaultKeyStore: VaultKeyStore {
    let userID: String
    let masterKey: Data

    func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey? {
        guard userID.lowercased() == self.userID.lowercased() else { return nil }
        return VaultStoredKey(masterKeyData: masterKey, isSyncedToICloud: false)
    }

    func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError) {}
    func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError) {}
}

private struct UnauthenticatedStubAPIClient: APIClientProtocol {
    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO { throw .unauthenticated }
    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO { throw .unauthenticated }
    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unauthenticated }
    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL { throw .unauthenticated }
    func deleteBlob(blobID: String) async throws(APIError) { throw .unauthenticated }
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { throw .unauthenticated }
    func getMe() async throws(APIError) -> ReaderProfile { throw .unauthenticated }
    func deleteMe() async throws(APIError) { throw .unauthenticated }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unauthenticated }
}

private actor RecordingSyncAndAiClient: APIClientProtocol, AiAPIClientProtocol {
    private(set) var calls: [String] = []
    private(set) var lastReflectionInput: GenerateReflectionInput?
    private(set) var lastInsightInput: GenerateInsightInput?
    private(set) var lastSummarizeInput: SummarizeNoteInput?
    private(set) var lastAskNotesInput: AskBookNotesInput?
    private let pulledProfile: ReaderProfile?
    private let summarizeHandler: (@Sendable (SummarizeNoteInput) async throws(APIError) -> String)?
    private let askNotesHandler: (@Sendable (AskBookNotesInput) async throws(APIError) -> AskBookNotesResult)?

    init(
        pulledProfile: ReaderProfile? = nil,
        summarizeHandler: (@Sendable (SummarizeNoteInput) async throws(APIError) -> String)? = nil,
        askNotesHandler: (@Sendable (AskBookNotesInput) async throws(APIError) -> AskBookNotesResult)? = nil
    ) {
        self.pulledProfile = pulledProfile
        self.summarizeHandler = summarizeHandler
        self.askNotesHandler = askNotesHandler
    }

    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO {
        calls.append("PushRecords")
        let now = Date()
        let committed = records.enumerated().map { index, item in
            EncryptedRecordDTO(
                recordID: item.recordID,
                version: item.version,
                ciphertext: item.ciphertext,
                updatedAt: now,
                deletedAt: item.deleted ? now : nil,
                syncSeq: Int64(index + 1)
            )
        }
        return PushRecordsResultDTO(nextCursor: Int64(committed.count), committed: committed, conflicts: [], serverTime: now)
    }

    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO {
        calls.append("PullRecords")
        return PullRecordsPageDTO(
            nextCursor: max(cursor, 1),
            hasMore: false,
            serverTime: Date(),
            records: [],
            profile: pulledProfile
        )
    }

    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL { throw .unavailable("unused") }
    func deleteBlob(blobID: String) async throws(APIError) {}
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { [] }
    func getMe() async throws(APIError) -> ReaderProfile {
        calls.append("GetMe")
        if let pulledProfile {
            return pulledProfile
        }
        throw .unavailable("unused")
    }
    func deleteMe() async throws(APIError) {}
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("unused") }

    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        throw .unavailable("unused")
    }

    func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult {
        calls.append("GenerateReflection")
        lastReflectionInput = input
        return StatelessReflectionResult(
            whatStayed: "Focus compounds.",
            whereStuck: "Context switching.",
            ahaMoments: "Deep blocks protect attention.",
            personalConnections: "Applies to morning planning.",
            suggestedActions: ["Block 90 minutes each morning"],
            summaryShort: "Protect deep work blocks."
        )
    }

    func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String {
        calls.append("GenerateInsight")
        lastInsightInput = input
        return "Your reading centers on deep focus and calm execution."
    }

    func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
        ["Focus"]
    }

    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        calls.append("SummarizeNote")
        lastSummarizeInput = input
        if let summarizeHandler {
            return try await summarizeHandler(input)
        }
        return "Concise summary."
    }

    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        calls.append("AskBookNotes")
        lastAskNotesInput = input
        if let askNotesHandler {
            return try await askNotesHandler(input)
        }
        let citedID = input.notes.last?.id ?? ""
        return AskBookNotesResult(
            answer: "Your notes emphasize healthy boundaries for sustainable giving.",
            directQuotes: citedID.isEmpty ? [] : [
                AskBookNotesQuote(noteID: citedID, quote: "Boundaries protect givers from burnout."),
            ],
            relatedNoteIDs: citedID.isEmpty ? [] : [citedID],
            insufficientNotes: false
        )
    }
}

private struct NoopStubMediaClient: MediaTransferClientProtocol {
    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {}
}
