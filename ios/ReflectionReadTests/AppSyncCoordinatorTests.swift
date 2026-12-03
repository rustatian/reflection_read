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
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> ReflectionDTO { throw .unauthenticated }
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unauthenticated }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unauthenticated }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) { throw .unauthenticated }
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { throw .unauthenticated }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { throw .unauthenticated }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unauthenticated }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unauthenticated }
    func deleteMe() async throws(APIError) { throw .unauthenticated }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unauthenticated }
}

private struct NoopStubMediaClient: MediaTransferClientProtocol {
    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {}
}
