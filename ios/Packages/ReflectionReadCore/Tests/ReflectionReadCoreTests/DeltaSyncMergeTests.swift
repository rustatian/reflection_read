import Foundation
import ReflectionReadCore
import SwiftData
import Testing

struct DeltaSyncMergeTests {
    private static let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func paginatesPullDeltaUpdatesCursorAndAppliesProfileEntitlementAndTombstones() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000501"
        let bookB = "01950000-0000-7000-8000-000000000502"
        let noteA = "01950000-0000-7000-8000-000000000503"
        let profile = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000599",
            displayName: "Olga",
            aiConsentAt: Self.baseTime,
            entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true, updatedAt: Self.baseTime),
            updatedAt: Self.baseTime
        )

        let apiClient = FakeAPIClient(pullDeltaHandler: { cursor, _ in
            if cursor == 0 {
                return DeltaPageDTO(
                    nextCursor: 100,
                    hasMore: true,
                    serverTime: Self.baseTime,
                    books: [
                        UserBookDTO(id: bookA, title: "Give and Take", author: "Adam Grant", currentPage: 50, progressPercent: 16, status: .reading, updatedAt: Self.baseTime, syncSeq: 90),
                        UserBookDTO(id: bookB, title: "Deleted Book", author: "Author", status: .reading, updatedAt: Self.baseTime, syncSeq: 100),
                    ],
                    notes: [
                        NoteDTO(id: noteA, userBookID: bookA, kind: .text, content: "Server transcript", updatedAt: Self.baseTime, syncSeq: 95),
                    ],
                    profile: profile,
                    entitlement: profile.entitlement
                )
            }
            return DeltaPageDTO(
                nextCursor: 150,
                hasMore: false,
                serverTime: Self.baseTime.addingTimeInterval(10),
                books: [
                    UserBookDTO(id: bookB, title: "Deleted Book", author: "Author", status: .reading, updatedAt: Self.baseTime.addingTimeInterval(5), deletedAt: Self.baseTime.addingTimeInterval(5), syncSeq: 150),
                ],
                profile: profile,
                entitlement: profile.entitlement
            )
        })

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.baseTime }
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.pulledPages == 2)
        #expect(report.finalCursor == 150)
        #expect(try await engine.currentCursor() == 150)
        #expect(await apiClient.pullCursors == [0, 100])

        let readContext = ModelContext(container)
        let activeBooks = try readContext.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        #expect(activeBooks.map(\.id) == [bookA])
        #expect(activeBooks.first?.notesCount == 1)

        let allBooks = try readContext.fetch(FetchDescriptor<LocalBook>())
        let deletedBook = try #require(allBooks.first(where: { $0.id == bookB }))
        #expect(deletedBook.deletedAt != nil)
        #expect(deletedBook.syncSeq == 150)

        let profiles = try readContext.fetch(FetchDescriptor<LocalReaderProfile>())
        #expect(profiles.first?.displayName == "Olga")

        let entitlements = try readContext.fetch(FetchDescriptor<LocalEntitlement>())
        #expect(entitlements.first?.tier == .pro)
    }

    @Test
    func resolvesEntityLWWConflictsWithPendingLocalMutations() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookKeepLocal = "01950000-0000-7000-8000-000000000601"
        let bookRemoteWins = "01950000-0000-7000-8000-000000000602"
        let localTime = Self.baseTime.addingTimeInterval(60)

        let apiClient = FakeAPIClient(
            pullDeltaHandler: { _, _ in
                DeltaPageDTO(
                    nextCursor: 200,
                    hasMore: false,
                    serverTime: localTime.addingTimeInterval(30),
                    books: [
                        // Older remote update -> newer pending local mutation must survive.
                        UserBookDTO(id: bookKeepLocal, title: "Older Remote Title", author: "Author", currentPage: 10, status: .reading, updatedAt: Self.baseTime, syncSeq: 190),
                        // Newer remote update -> remote wins LWW over older pending local mutation.
                        UserBookDTO(id: bookRemoteWins, title: "Newer Remote Title", author: "Author", currentPage: 250, status: .reading, updatedAt: localTime.addingTimeInterval(20), syncSeq: 200),
                    ]
                )
            },
            addBookHandler: { _, _ throws(APIError) in
                throw .unavailable("offline during push")
            }
        )

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { localTime }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookKeepLocal, title: "Newer Local Title", author: "Author", currentPage: 99))
        try await engine.addBookLocally(AddBookMutation(id: bookRemoteWins, title: "Older Local Title", author: "Author", currentPage: 40))

        // Outbox push fails transiently, then PullDelta runs with both remote records.
        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let books = try readContext.fetch(FetchDescriptor<LocalBook>())
        let keptLocal = try #require(books.first(where: { $0.id == bookKeepLocal }))
        let remoteWon = try #require(books.first(where: { $0.id == bookRemoteWins }))

        #expect(keptLocal.title == "Newer Local Title")
        #expect(keptLocal.currentPage == 99)
        #expect(remoteWon.title == "Newer Remote Title")
        #expect(remoteWon.currentPage == 250)
        #expect(remoteWon.syncSeq == 200)
    }

    @Test
    func serverTombstoneSupersedesPendingLocalUpdateAndPrunesObsoleteOutboxEntry() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000701"
        let deleteTime = Self.baseTime.addingTimeInterval(10)

        let apiClient = FakeAPIClient(
            pullDeltaHandler: { _, _ in
                DeltaPageDTO(
                    nextCursor: 300,
                    hasMore: false,
                    serverTime: deleteTime,
                    books: [
                        UserBookDTO(id: bookID, title: "Deleted Elsewhere", author: "Author", updatedAt: deleteTime, deletedAt: deleteTime, syncSeq: 300),
                    ]
                )
            },
            updateBookHandler: { _, _ throws(APIError) in
                throw .unavailable("offline before pull")
            }
        )

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.baseTime }
        )

        // Seed book and reflection directly as previously synced, then queue a local update.
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Existing Book", author: "Author", updatedAt: Self.baseTime, syncSeq: 50))
        seedContext.insert(
            LocalReflection(
                id: "01950000-0000-7000-8000-000000000702",
                userBookID: bookID,
                status: .ready,
                updatedAt: Self.baseTime,
                syncSeq: 51
            )
        )
        try seedContext.save()

        try await engine.updateBookLocally(UpdateBookMutation(id: bookID, currentPage: 80))
        #expect(try await engine.pendingOutboxCount() == 1)

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(book.deletedAt == deleteTime)
        let reflection = try #require(try readContext.fetch(FetchDescriptor<LocalReflection>()).first)
        #expect(reflection.deletedAt == deleteTime)
        #expect(try await engine.pendingOutboxCount() == 0)
    }

    @Test
    func remoteNoteTombstoneRemovesCachedLocalAudioFile() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000751"
        let noteID = "01950000-0000-7000-8000-000000000752"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "remote-delete-audio-\(UUID().uuidString).m4a")
        try Data([0x10, 0x20]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let deleteTime = Self.baseTime.addingTimeInterval(30)
        let apiClient = FakeAPIClient(
            pullDeltaHandler: { _, _ in
                DeltaPageDTO(
                    nextCursor: 400,
                    hasMore: false,
                    serverTime: deleteTime,
                    notes: [
                        NoteDTO(id: noteID, userBookID: bookID, kind: .voice, updatedAt: deleteTime, deletedAt: deleteTime, syncSeq: 400),
                    ]
                )
            }
        )
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .voice,
                localAudioPath: tempAudioURL.path,
                transcriptionStatus: .ready,
                updatedAt: Self.baseTime,
                syncSeq: 100
            )
        )
        try seedContext.save()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.baseTime }
        )

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.deletedAt == deleteTime)
        #expect(note.localAudioPath == nil)
        #expect(FileManager.default.fileExists(atPath: tempAudioURL.path) == false)
    }
}
