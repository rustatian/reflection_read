import Foundation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

@MainActor
struct AppSyncCoordinatorTests {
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

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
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
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        let profile = ReaderProfile(id: "01950000-0000-7000-8000-000000000001", displayName: "Olga")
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
    func generateBookReflectionFlushesPendingOutboxBeforeCallingRPC() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000911"
        let noteID = "01950000-0000-7000-8000-000000000912"
        let recorder = RecordingReflectionAPIClient()

        let seedEngine = await SyncEngine.create(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient()
        )
        try await seedEngine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"))
        try await seedEngine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteID, userBookID: bookID, content: "Deep focus creates value.", createdAt: Date())
        )

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-reflect-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        _ = try await coordinator.generateBookReflection(userBookID: bookID)

        let recordedCalls = await recorder.calls
        let noteIndex = try #require(recordedCalls.firstIndex(of: "CreateTextNote"))
        let reflectIndex = try #require(recordedCalls.firstIndex(of: "GenerateBookReflection"))
        #expect(noteIndex < reflectIndex)
    }

    @Test
    func exportMyDataReturnsArchiveAndAppliesRevokedProfileLocally() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingReflectionAPIClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let archive = try await coordinator.exportMyData()
        #expect(archive.filename == "reflection-read-export-2026-12-04.json")
        #expect(archive.schemaVersion == "2026-12-v1")
        #expect(archive.jsonData == Data(#"{"profile":{"display_name":"Olga"}}"#.utf8))

        let consented = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            displayName: "Olga",
            aiConsentAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        await coordinator.applyUpdatedProfile(consented)
        let revoked = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            displayName: "Olga",
            aiConsentAt: nil
        )
        await coordinator.applyUpdatedProfile(revoked)

        let readContext = ModelContext(container)
        let profiles = try readContext.fetch(FetchDescriptor<LocalReaderProfile>())
        let stored = try #require(profiles.first)
        #expect(stored.aiConsentAt == nil)
    }

    @Test
    func exportMyDataTriggersUnauthenticatedCallbackWhenRejected() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-export-unauth-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: UnauthenticatedStubAPIClient(),
            mediaClient: NoopStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        var unauthCalled = false
        coordinator.onUnauthenticated = {
            unauthCalled = true
        }

        await #expect(throws: APIError.unauthenticated) {
            _ = try await coordinator.exportMyData()
        }
        #expect(unauthCalled == true)
    }

    @Test
    func syncNowPropagatesRemoteProfileUpdatesViaOnProfileSynced() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "sync-coord-profile-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteRevokedProfile = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            displayName: "Olga",
            aiConsentAt: nil
        )
        let recorder = RecordingReflectionAPIClient(pulledProfile: remoteRevokedProfile)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: NoopStubMediaClient(),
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
}

private struct UnauthenticatedStubAPIClient: APIClientProtocol {
    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO { throw .unauthenticated }
    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unauthenticated }
    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unauthenticated }
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) { throw .unauthenticated }
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo { throw .unauthenticated }
    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unauthenticated }
    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult { throw .unauthenticated }
    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unauthenticated }
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) { throw .unauthenticated }
    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unauthenticated }
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { throw .unauthenticated }
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult { throw .unauthenticated }
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unauthenticated }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unauthenticated }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) { throw .unauthenticated }
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { throw .unauthenticated }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { throw .unauthenticated }
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO { throw .unauthenticated }
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult { throw .unauthenticated }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unauthenticated }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unauthenticated }
    func deleteMe() async throws(APIError) { throw .unauthenticated }
    func exportMyData() async throws(APIError) -> DataExportArchive { throw .unauthenticated }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unauthenticated }
}

private actor RecordingReflectionAPIClient: APIClientProtocol {
    private(set) var calls: [String] = []
    private let pulledProfile: ReaderProfile?

    init(pulledProfile: ReaderProfile? = nil) {
        self.pulledProfile = pulledProfile
    }

    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO {
        calls.append("PullDelta")
        return DeltaPageDTO(
            nextCursor: max(cursor, 1),
            hasMore: false,
            serverTime: Date(),
            profile: pulledProfile
        )
    }

    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO {
        calls.append("AddBook")
        return UserBookDTO(id: mutation.id, title: mutation.title, author: mutation.author, syncSeq: 1)
    }

    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("unused") }
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) {}
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }

    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append("CreateTextNote")
        return NoteDTO(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .text,
            content: mutation.content,
            transcriptionStatus: .ready,
            createdAt: mutation.createdAt,
            updatedAt: mutation.createdAt,
            syncSeq: 2
        )
    }

    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult { throw .unavailable("unused") }
    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) {}
    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { throw .unavailable("unused") }

    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult {
        calls.append("GenerateBookReflection")
        return GenerateReflectionResult(
            reflection: ReflectionDTO(
                id: "01950000-0000-7000-8000-000000000999",
                userBookID: userBookID,
                version: 1,
                status: .queued,
                syncSeq: 3
            ),
            actions: [],
            queued: true
        )
    }

    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) {}
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { [] }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { [] }
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO { throw .unavailable("unused") }
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult { throw .unavailable("unused") }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unavailable("unused") }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func deleteMe() async throws(APIError) {}
    func exportMyData() async throws(APIError) -> DataExportArchive {
        calls.append("ExportMyData")
        return DataExportArchive(
            jsonData: Data(#"{"profile":{"display_name":"Olga"}}"#.utf8),
            filename: "reflection-read-export-2026-12-04.json",
            exportedAt: Date(timeIntervalSince1970: 1_800_000_000),
            schemaVersion: "2026-12-v1"
        )
    }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("unused") }
}

private struct NoopStubMediaClient: MediaTransferClientProtocol {
    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {}
}
