import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
import UIKit
@testable import ReflectionRead

@MainActor
struct AddBookViewModelTests {
    @Test
    func debouncedSearchCancelsRapidKeystrokesAndQueriesFinalText() async throws {
        let queries = Mutex<[String]>([])
        let sample = BookSearchItemDTO(
            catalogBookID: "01950000-0000-7000-8000-000000000801",
            title: "Give and Take",
            author: "Adam Grant",
            publishedYear: 2013,
            pageCount: 320,
            suggestedSkills: ["Leadership", "Collaboration"]
        )

        let viewModel = AddBookViewModel(
            searchBooks: { query, _, _ in
                queries.withLock { $0.append(query) }
                return [sample]
            },
            suggestSkills: { _, _, _, _ in [] },
            saveBook: { _, _, _ in "unused" },
            debounceDuration: .milliseconds(25)
        )

        viewModel.searchQuery = "Gi"
        viewModel.onSearchQueryChanged()
        viewModel.searchQuery = "Give"
        viewModel.onSearchQueryChanged()
        viewModel.searchQuery = "Give and"
        viewModel.onSearchQueryChanged()

        await viewModel.searchTask?.value

        #expect(queries.withLock { $0 } == ["Give and"])
        #expect(viewModel.searchResults == [sample])
        #expect(viewModel.isSearching == false)
    }

    @Test
    func searchByScannedISBNAutoFillsSingleResultWithoutCancellationFromOnChange() async throws {
        let isbnCalls = Mutex<[(query: String, isbn: String?, limit: Int)]>([])
        let sample = BookSearchItemDTO(
            catalogBookID: "01950000-0000-7000-8000-000000000811",
            isbn13: "9780143124986",
            title: "Give and Take",
            author: "Adam Grant",
            publishedYear: 2013,
            pageCount: 320,
            suggestedSkills: ["Leadership", "Collaboration"]
        )

        let viewModel = AddBookViewModel(
            searchBooks: { query, isbn, limit in
                isbnCalls.withLock { $0.append((query, isbn, limit)) }
                return [sample]
            },
            suggestSkills: { _, _, _, _ in [] },
            saveBook: { _, _, _ in "unused" },
            debounceDuration: .milliseconds(25)
        )

        viewModel.searchByScannedISBN("978-0-14-312498-6")
        // Simulate SwiftUI firing .onChange(of: viewModel.searchQuery) on the next frame.
        viewModel.onSearchQueryChanged()

        await viewModel.searchTask?.value

        let recorded = isbnCalls.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded.first?.query == "")
        #expect(recorded.first?.isbn == "9780143124986")
        #expect(recorded.first?.limit == 5)
        #expect(viewModel.title == "Give and Take")
        #expect(viewModel.author == "Adam Grant")
        #expect(viewModel.skills == ["Leadership", "Collaboration"])
    }

    @Test
    func selectingSearchResultAutoFillsDetailsAndFetchesSuggestedSkillsWhenEmpty() async throws {
        let suggestedCalls = Mutex<Int>(0)
        let item = BookSearchItemDTO(
            catalogBookID: "01950000-0000-7000-8000-000000000802",
            title: "Give and Take",
            author: "Adam Grant",
            publishedYear: 2013,
            pageCount: 320,
            coverURL: URL(string: "https://storage.googleapis.com/covers/give-and-take.webp"),
            suggestedSkills: []
        )

        let viewModel = AddBookViewModel(
            searchBooks: { _, _, _ in [item] },
            suggestSkills: { catalogID, title, author, _ in
                suggestedCalls.withLock { $0 += 1 }
                #expect(catalogID == item.catalogBookID)
                #expect(title == "Give and Take")
                #expect(author == "Adam Grant")
                return ["Leadership", "Collaboration", "Work & Culture"]
            },
            saveBook: { _, _, _ in "unused" },
            debounceDuration: .milliseconds(10)
        )

        viewModel.selectSearchResult(item)
        await viewModel.suggestSkillsTask?.value

        #expect(viewModel.selectedCatalogBookID == item.catalogBookID)
        #expect(viewModel.title == "Give and Take")
        #expect(viewModel.author == "Adam Grant")
        #expect(viewModel.yearText == "2013")
        #expect(viewModel.pagesText == "320")
        #expect(viewModel.remoteCoverURL == item.coverURL)
        #expect(suggestedCalls.withLock { $0 } == 1)
        #expect(viewModel.skills == ["Leadership", "Collaboration", "Work & Culture"])
        #expect(viewModel.isSuggestingSkills == false)
    }

    @Test
    func selectingSearchResultCollapsesSearchResultsList() async throws {
        let item = BookSearchItemDTO(
            catalogBookID: "01950000-0000-7000-8000-000000000812",
            title: "Deep Work",
            author: "Cal Newport",
            publishedYear: 2016,
            pageCount: 304,
            suggestedSkills: ["Focus"]
        )
        let viewModel = AddBookViewModel(
            searchBooks: { _, _, _ in [item] },
            suggestSkills: { _, _, _, _ in [] },
            saveBook: { _, _, _ in "unused" },
            debounceDuration: .milliseconds(10)
        )

        viewModel.searchQuery = "Deep"
        viewModel.onSearchQueryChanged()
        await viewModel.searchTask?.value
        #expect(viewModel.searchResults == [item])

        viewModel.selectSearchResult(item)
        #expect(viewModel.searchResults.isEmpty)
        #expect(viewModel.title == "Deep Work")
    }

    @Test
    func manualSkillEditPreventsLateSuggestedSkillsFromOverwriting() async throws {
        let gate = TestAsyncGate()
        let item = BookSearchItemDTO(
            catalogBookID: "01950000-0000-7000-8000-000000000803",
            title: "Deep Work",
            author: "Cal Newport",
            publishedYear: 2016,
            pageCount: 304,
            suggestedSkills: []
        )

        let viewModel = AddBookViewModel(
            searchBooks: { _, _, _ in [] },
            suggestSkills: { _, _, _, _ in
                await gate.signalStartedAndWaitToResume()
                return ["Focus", "Productivity"]
            },
            saveBook: { _, _, _ in "unused" },
            debounceDuration: .milliseconds(10)
        )

        viewModel.selectSearchResult(item)
        await gate.waitUntilStarted()

        viewModel.newSkillText = "Systems"
        viewModel.commitNewSkill()
        await gate.resume()
        await viewModel.suggestSkillsTask?.value

        #expect(viewModel.skills == ["Systems"])
    }

    @Test
    func manualBookEntryWithCustomCoverPersistsOfflineInSwiftDataAndEnqueuesOutbox() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "add-book-cover-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let coverStore = BookCoverFileStore(baseDirectory: tempDir)

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: OfflineLibraryStubAPIClient(),
            mediaClient: NoopLibraryStubMediaClient(),
            coverFileStore: coverStore,
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let viewModel = AddBookViewModel(
            searchBooks: { query, isbn, limit throws(APIError) in
                try await coordinator.searchBooks(query: query, isbn: isbn, limit: limit)
            },
            suggestSkills: { catalogID, title, author, subjects throws(APIError) in
                try await coordinator.suggestSkills(catalogBookID: catalogID, title: title, author: author, subjects: subjects)
            },
            saveBook: { mutation, coverURLString, coverUpload throws(APIError) in
                try await coordinator.addBook(
                    mutation,
                    coverURLString: coverURLString,
                    coverUpload: coverUpload
                )
            },
            coverFileStore: coverStore,
            debounceDuration: .milliseconds(10)
        )

        viewModel.title = "The Psychology of Money"
        viewModel.author = "Morgan Housel"
        viewModel.yearText = "2020"
        viewModel.pagesText = "256"
        viewModel.newSkillText = "Finance"
        viewModel.commitNewSkill()
        await viewModel.setPickedPhotoData(Self.makeSamplePNGData())

        let saved = await viewModel.saveBook()
        #expect(saved == true)

        let readContext = ModelContext(container)
        let books = try readContext.fetch(FetchDescriptor<LocalBook>())
        let book = try #require(books.first)
        #expect(book.title == "The Psychology of Money")
        #expect(book.author == "Morgan Housel")
        #expect(book.publishedYear == 2020)
        #expect(book.pageCount == 256)
        #expect(book.skillNames == ["Finance"])
        #expect(UUIDv7.isValid(book.id))

        let coverPath = try #require(book.customCoverLocalPath)
        #expect(FileManager.default.fileExists(atPath: coverPath))

        let outboxCount = try readContext.fetchCount(FetchDescriptor<LocalOutboxEntry>())
        #expect(outboxCount == 2)
    }

    @Test
    func updatingReadingProgressPersistsOfflineAndComputesPercentage() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "progress-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: OfflineLibraryStubAPIClient(),
            mediaClient: NoopLibraryStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let bookID = try await coordinator.addBook(
            AddBookMutation(
                id: UUIDv7.generate(),
                title: "Give and Take",
                author: "Adam Grant",
                publishedYear: 2013,
                pageCount: 320,
                currentPage: 0,
                status: .reading,
                skills: ["Leadership"]
            ),
            coverURLString: nil,
            coverUpload: nil
        )

        try await coordinator.updateBook(
            UpdateBookMutation(
                id: bookID,
                currentPage: 109,
                status: .reading
            )
        )

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(book.currentPage == 109)
        #expect(book.progressPercent == 34)
        #expect(book.status == .reading)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 2)
    }

    private static func makeSamplePNGData() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60))
        return renderer.pngData { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
    }
}

private actor TestAsyncGate {
    private var started = false
    private var resumed = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func signalStartedAndWaitToResume() async {
        started = true
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()

        if resumed { return }
        await withCheckedContinuation { continuation in
            resumeWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func resume() {
        resumed = true
        for waiter in resumeWaiters {
            waiter.resume()
        }
        resumeWaiters.removeAll()
    }
}

private struct OfflineLibraryStubAPIClient: APIClientProtocol {
    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO { throw .unavailable("offline") }
    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("offline") }
    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("offline") }
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("offline") }
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo { throw .unavailable("offline") }
    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("offline") }
    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult { throw .unavailable("offline") }
    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("offline") }
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("offline") }
    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("offline") }
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { throw .unavailable("offline") }
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult { throw .unavailable("offline") }
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("offline") }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("offline") }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("offline") }
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { throw .unavailable("offline") }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { throw .unavailable("offline") }
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO { throw .unavailable("offline") }
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult { throw .unavailable("offline") }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unavailable("offline") }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("offline") }
    func deleteMe() async throws(APIError) { throw .unavailable("offline") }
    func exportMyData() async throws(APIError) -> DataExportArchive { throw .unavailable("offline") }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("offline") }
}

private struct NoopLibraryStubMediaClient: MediaTransferClientProtocol {
    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {}
}
