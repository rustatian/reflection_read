import Foundation
import ReflectionReadCore
import SwiftData
import Testing

@Suite("Encrypted PullRecords Merge and Vault Lock Behavior")
struct DeltaSyncMergeTests {
    private static let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
    private static let userID = "01950000-0000-7000-8000-000000000599"
    private static let masterKey = Data((0..<32).map(UInt8.init))
    private static let credentials = VaultSyncCredentials(userID: userID, masterKey: masterKey)

    private static func encrypt(
        _ envelope: EncryptedRecordEnvelope,
        recordID: String,
        version: UInt64,
        syncSeq: Int64,
        deletedAt: Date? = nil
    ) throws -> EncryptedRecordDTO {
        let ciphertext = try envelope.encrypt(
            masterKey: masterKey,
            userID: userID,
            recordID: recordID,
            version: version
        )
        return EncryptedRecordDTO(
            recordID: recordID,
            version: version,
            ciphertext: ciphertext,
            updatedAt: envelope.updatedAt,
            deletedAt: deletedAt ?? envelope.deletedAt,
            syncSeq: syncSeq
        )
    }

    @Test(
        "Paginates PullRecords, decrypts entities, cascades tombstones, and merges account metadata without wiping E2EE profile"
    )
    func paginatesPullRecordsDecryptsEntitiesAndPreservesEncryptedProfile() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000501"
        let bookB = "01950000-0000-7000-8000-000000000502"
        let noteA = "01950000-0000-7000-8000-000000000503"

        let recBookA = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .book,
                updatedAt: Self.baseTime,
                payload: .book(
                    BookRecordPayload(
                        id: bookA,
                        title: "Give and Take",
                        author: "Adam Grant",
                        currentPage: 50,
                        progressPercent: 16,
                        statusRaw: ReadingStatusValue.reading.rawValue,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: bookA,
            version: 1,
            syncSeq: 90
        )
        let recBookB = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .book,
                updatedAt: Self.baseTime,
                payload: .book(
                    BookRecordPayload(
                        id: bookB,
                        title: "Deleted Book",
                        author: "Author",
                        statusRaw: ReadingStatusValue.reading.rawValue,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: bookB,
            version: 1,
            syncSeq: 92
        )
        let recNoteA = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .note,
                updatedAt: Self.baseTime,
                payload: .note(
                    NoteRecordPayload(
                        id: noteA,
                        userBookID: bookA,
                        kindRaw: NoteKindValue.text.rawValue,
                        content: "Encrypted note from Device A",
                        aiSummary: "Summary from Device A",
                        transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: noteA,
            version: 1,
            syncSeq: 95
        )
        let recProfile = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .profile,
                updatedAt: Self.baseTime,
                payload: .profile(
                    ProfileRecordPayload(
                        displayName: "Olga",
                        roleHeadline: "People Leader",
                        bio: "Non-fiction reader",
                        focusSkillNames: ["Leadership"]
                    )
                )
            ),
            recordID: Self.userID,
            version: 1,
            syncSeq: 98
        )
        let recBookBTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(
                entityType: .book,
                deletedAt: Self.baseTime.addingTimeInterval(5)
            ),
            recordID: bookB,
            version: 2,
            syncSeq: 150,
            deletedAt: Self.baseTime.addingTimeInterval(5)
        )

        let accountProfile = ReaderProfile(
            id: Self.userID,
            aiConsentAt: Self.baseTime,
            entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true, updatedAt: Self.baseTime),
            quota: QuotaInfo(
                voiceMinutesUsed: 4.0, voiceMinutesLimit: 120, reflectionsUsed: 3, reflectionsLimit: 30,
                insightsUsed: 1, insightsLimit: 30, periodResetsAt: Self.baseTime.addingTimeInterval(86_400)),
            updatedAt: Self.baseTime
        )

        let apiClient = FakeAPIClient(pullRecordsHandler: { cursor, _ in
            if cursor == 0 {
                return PullRecordsPageDTO(
                    nextCursor: 100,
                    hasMore: true,
                    serverTime: Self.baseTime,
                    records: [recBookA, recBookB, recNoteA, recProfile],
                    profile: accountProfile,
                    entitlement: accountProfile.entitlement
                )
            }
            return PullRecordsPageDTO(
                nextCursor: 150,
                hasMore: false,
                serverTime: Self.baseTime.addingTimeInterval(10),
                records: [recBookBTombstone],
                profile: accountProfile,
                entitlement: accountProfile.entitlement
            )
        })

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.baseTime }
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.pulledPages == 2)
        #expect(report.finalCursor == 150)
        #expect(report.skippedBecauseVaultLocked == false)
        #expect(try await engine.currentCursor() == 150)
        #expect(await apiClient.pullCursors == [0, 100])

        let readContext = ModelContext(container)
        let activeBooks = try readContext.fetch(
            FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        #expect(activeBooks.map(\.id) == [bookA])
        #expect(activeBooks.first?.notesCount == 1)
        #expect(activeBooks.first?.recordVersion == 1)

        let activeNotes = try readContext.fetch(
            FetchDescriptor<LocalNote>(predicate: #Predicate { $0.deletedAt == nil }))
        let syncedNote = try #require(activeNotes.first(where: { $0.id == noteA }))
        #expect(syncedNote.aiSummary == "Summary from Device A")

        let allBooks = try readContext.fetch(FetchDescriptor<LocalBook>())
        let deletedBook = try #require(allBooks.first(where: { $0.id == bookB }))
        #expect(deletedBook.deletedAt != nil)
        #expect(deletedBook.recordVersion == 2)
        #expect(deletedBook.syncSeq == 150)

        let profiles = try readContext.fetch(FetchDescriptor<LocalReaderProfile>())
        let localProfile = try #require(profiles.first)
        #expect(localProfile.displayName == "Olga")
        #expect(localProfile.roleHeadline == "People Leader")
        #expect(localProfile.focusSkillNames == ["Leadership"])
        #expect(localProfile.aiConsentAt == Self.baseTime)
        #expect(localProfile.voiceMinutesLimit == 120)
        #expect(localProfile.reflectionsLimit == 30)
        #expect(localProfile.insightsLimit == 30)

        let entitlements = try readContext.fetch(FetchDescriptor<LocalEntitlement>())
        #expect(entitlements.first?.tier == .pro)
    }

    @Test("Resolves LWW conflicts on PullRecords when pending local edits exist")
    func resolvesPullLWWConflictsWithPendingLocalMutations() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookKeepLocal = "01950000-0000-7000-8000-000000000601"
        let bookRemoteWins = "01950000-0000-7000-8000-000000000602"
        let localTime = Self.baseTime.addingTimeInterval(60)

        let olderRemote = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .book,
                updatedAt: Self.baseTime,
                payload: .book(
                    BookRecordPayload(
                        id: bookKeepLocal,
                        title: "Older Remote Title",
                        author: "Author",
                        currentPage: 10,
                        statusRaw: ReadingStatusValue.reading.rawValue,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: bookKeepLocal,
            version: 2,
            syncSeq: 190
        )
        let newerRemote = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .book,
                updatedAt: localTime.addingTimeInterval(20),
                payload: .book(
                    BookRecordPayload(
                        id: bookRemoteWins,
                        title: "Newer Remote Title",
                        author: "Author",
                        currentPage: 250,
                        statusRaw: ReadingStatusValue.reading.rawValue,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: bookRemoteWins,
            version: 3,
            syncSeq: 200
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { _ throws(APIError) in
                throw .unavailable("offline during push")
            },
            pullRecordsHandler: { _, _ in
                PullRecordsPageDTO(
                    nextCursor: 200,
                    hasMore: false,
                    serverTime: localTime.addingTimeInterval(30),
                    records: [olderRemote, newerRemote]
                )
            }
        )

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localTime }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookKeepLocal, title: "Newer Local Title", author: "Author", currentPage: 99))
        try await engine.addBookLocally(
            AddBookMutation(id: bookRemoteWins, title: "Older Local Title", author: "Author", currentPage: 40))

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.finalCursor == 200)
        // Newer remote pruned its pending outbox entry, while newer local stays queued to push on top of version 2.
        #expect(report.pendingOutboxCount == 1)

        let readContext = ModelContext(container)
        let books = try readContext.fetch(FetchDescriptor<LocalBook>())
        let kept = try #require(books.first(where: { $0.id == bookKeepLocal }))
        #expect(kept.title == "Newer Local Title")
        #expect(kept.currentPage == 99)
        #expect(kept.recordVersion == 2)

        let overwritten = try #require(books.first(where: { $0.id == bookRemoteWins }))
        #expect(overwritten.title == "Newer Remote Title")
        #expect(overwritten.currentPage == 250)
        #expect(overwritten.recordVersion == 3)
    }

    @Test("Decryption failure aborts PullRecords page without advancing sync cursor")
    func decryptionFailureDoesNotAdvanceCursor() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000701"
        let corruptedRecord = EncryptedRecordDTO(
            recordID: bookID,
            version: 1,
            ciphertext: Data(repeating: 0x01, count: 64),
            updatedAt: Self.baseTime,
            syncSeq: 500
        )

        let apiClient = FakeAPIClient(pullRecordsHandler: { _, _ in
            PullRecordsPageDTO(
                nextCursor: 500,
                hasMore: false,
                serverTime: Self.baseTime,
                records: [corruptedRecord]
            )
        })

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.baseTime }
        )

        let error = await #expect(throws: APIError.self) {
            _ = try await engine.syncNow(ignoreBackoff: true)
        }
        if case .failedPrecondition = error {
            // Expected decryption error.
        } else {
            Issue.record("Expected failedPrecondition, got \(String(describing: error))")
        }
        #expect(try await engine.currentCursor() == 0)
    }

    @Test("Locked vault skips network sync cleanly and preserves local outbox entries")
    func lockedVaultSkipsSyncAndPreservesOutbox() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { nil },
            now: { Self.baseTime }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: "01950000-0000-7000-8000-000000000801", title: "Offline Book", author: "Author")
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.skippedBecauseVaultLocked == true)
        #expect(report.flushedCount == 0)
        #expect(report.pulledPages == 0)
        #expect(report.pendingOutboxCount == 1)
        #expect(await apiClient.calls.isEmpty)
    }

    @Test("Newer remote note update with nil aiSummary clears stale local summary")
    func remoteNoteUpdateWithNilAISummaryClearsStaleLocalSummary() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000810"
        let noteID = "01950000-0000-7000-8000-000000000811"
        let olderTime = Self.baseTime
        let newerTime = Self.baseTime.addingTimeInterval(60)

        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(
                id: bookID, title: "Give and Take", author: "Adam Grant", createdAt: olderTime, updatedAt: olderTime))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: "Old local note text",
                aiSummary: "Stale local summary",
                transcriptionStatus: .ready,
                createdAt: olderTime,
                updatedAt: olderTime,
                recordVersion: 1
            )
        )
        try seedContext.save()

        let remoteUpdatedNote = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .note,
                updatedAt: newerTime,
                payload: .note(
                    NoteRecordPayload(
                        id: noteID,
                        userBookID: bookID,
                        kindRaw: NoteKindValue.text.rawValue,
                        content: "Edited remote note text",
                        aiSummary: nil,
                        transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                        createdAt: olderTime
                    )
                )
            ),
            recordID: noteID,
            version: 2,
            syncSeq: 220
        )

        let apiClient = FakeAPIClient(pullRecordsHandler: { _, _ in
            PullRecordsPageDTO(
                nextCursor: 220,
                hasMore: false,
                serverTime: newerTime,
                records: [remoteUpdatedNote]
            )
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { newerTime }
        )

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let mergedNote = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(mergedNote.content == "Edited remote note text")
        #expect(mergedNote.aiSummary == nil)
        #expect(mergedNote.effectiveContentUpdatedAt == newerTime)
        #expect(mergedNote.recordVersion == 2)
    }

    @Test("Remote summary-only note update preserves effectiveContentUpdatedAt")
    func remoteSummaryOnlyUpdatePreservesContentUpdatedAt() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000820"
        let explicitNoteID = "01950000-0000-7000-8000-000000000821"
        let legacyNoteID = "01950000-0000-7000-8000-000000000822"
        let contentTime = Self.baseTime
        let summaryTime = Self.baseTime.addingTimeInterval(180)

        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(
                id: bookID, title: "Deep Work", author: "Cal Newport", createdAt: contentTime, updatedAt: contentTime))
        seedContext.insert(
            LocalNote(
                id: explicitNoteID,
                userBookID: bookID,
                kind: .text,
                content: "Unchanged note body.",
                transcriptionStatus: .ready,
                createdAt: contentTime,
                updatedAt: contentTime,
                contentUpdatedAt: contentTime,
                recordVersion: 1
            )
        )
        seedContext.insert(
            LocalNote(
                id: legacyNoteID,
                userBookID: bookID,
                kind: .text,
                content: "Another unchanged note.",
                transcriptionStatus: .ready,
                createdAt: contentTime,
                updatedAt: contentTime,
                contentUpdatedAt: contentTime,
                recordVersion: 1
            )
        )
        try seedContext.save()

        let remoteWithExplicitTimestamp = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .note,
                updatedAt: summaryTime,
                payload: .note(
                    NoteRecordPayload(
                        id: explicitNoteID,
                        userBookID: bookID,
                        kindRaw: NoteKindValue.text.rawValue,
                        content: "Unchanged note body.",
                        aiSummary: "Updated remote summary.",
                        transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                        createdAt: contentTime,
                        contentUpdatedAt: contentTime
                    )
                )
            ),
            recordID: explicitNoteID,
            version: 2,
            syncSeq: 221
        )
        let remoteWithoutExplicitTimestamp = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .note,
                updatedAt: summaryTime,
                payload: .note(
                    NoteRecordPayload(
                        id: legacyNoteID,
                        userBookID: bookID,
                        kindRaw: NoteKindValue.text.rawValue,
                        content: "Another unchanged note.",
                        aiSummary: "Remote summary from legacy payload.",
                        transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                        createdAt: contentTime
                    )
                )
            ),
            recordID: legacyNoteID,
            version: 2,
            syncSeq: 222
        )

        let apiClient = FakeAPIClient(pullRecordsHandler: { _, _ in
            PullRecordsPageDTO(
                nextCursor: 222,
                hasMore: false,
                serverTime: summaryTime,
                records: [remoteWithExplicitTimestamp, remoteWithoutExplicitTimestamp]
            )
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { summaryTime }
        )

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let explicitMerged = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == explicitNoteID })).first)
        #expect(explicitMerged.aiSummary == "Updated remote summary.")
        #expect(explicitMerged.updatedAt == summaryTime)
        #expect(explicitMerged.effectiveContentUpdatedAt == contentTime)

        let legacyMerged = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == legacyNoteID })).first)
        #expect(legacyMerged.aiSummary == "Remote summary from legacy payload.")
        #expect(legacyMerged.updatedAt == summaryTime)
        #expect(legacyMerged.effectiveContentUpdatedAt == contentTime)
    }

    @Test("Remote quote pull resolves LWW conflicts and book tombstone cascades onto child quotes")
    func remoteQuotePullLWWAndBookTombstoneCascade() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000830"
        let bookB = "01950000-0000-7000-8000-000000000831"
        let quoteKeepLocal = "01950000-0000-7000-8000-000000000832"
        let quoteRemoteWins = "01950000-0000-7000-8000-000000000833"
        let quoteCascadedDelete = "01950000-0000-7000-8000-000000000834"

        let localTime = Self.baseTime.addingTimeInterval(30)
        let olderRemoteTime = Self.baseTime.addingTimeInterval(10)
        let newerRemoteTime = Self.baseTime.addingTimeInterval(90)

        let recRemoteOlder = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .quote,
                updatedAt: olderRemoteTime,
                payload: .quote(
                    QuoteRecordPayload(
                        id: quoteKeepLocal,
                        userBookID: bookA,
                        text: "Stale remote quote",
                        location: "p. 10",
                        note: nil,
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: quoteKeepLocal,
            version: 2,
            syncSeq: 301
        )
        let recRemoteNewer = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .quote,
                updatedAt: newerRemoteTime,
                payload: .quote(
                    QuoteRecordPayload(
                        id: quoteRemoteWins,
                        userBookID: bookA,
                        text: "Authoritative remote quote",
                        location: "p. 44",
                        note: "Updated elsewhere",
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: quoteRemoteWins,
            version: 2,
            syncSeq: 302
        )
        let recBookBTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .book, deletedAt: newerRemoteTime),
            recordID: bookB,
            version: 2,
            syncSeq: 303,
            deletedAt: newerRemoteTime
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { _ throws(APIError) in
                throw .unavailable("offline during push")
            },
            pullRecordsHandler: { _, _ in
                PullRecordsPageDTO(
                    nextCursor: 303,
                    hasMore: false,
                    serverTime: newerRemoteTime,
                    records: [recRemoteOlder, recRemoteNewer, recBookBTombstone]
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localTime }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteKeepLocal, userBookID: bookA, text: "Newer local quote", location: "p. 11",
                createdAt: localTime)
        )
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteRemoteWins, userBookID: bookA, text: "Older local quote", location: "p. 40",
                createdAt: Self.baseTime)
        )
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteCascadedDelete, userBookID: bookB, text: "Child quote on book B", location: nil,
                createdAt: Self.baseTime)
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.finalCursor == 303)

        let readContext = ModelContext(container)
        let quotes = try readContext.fetch(FetchDescriptor<LocalQuote>())

        let kept = try #require(quotes.first(where: { $0.id == quoteKeepLocal }))
        #expect(kept.text == "Newer local quote")
        #expect(kept.location == "p. 11")

        let overwritten = try #require(quotes.first(where: { $0.id == quoteRemoteWins }))
        #expect(overwritten.text == "Authoritative remote quote")
        #expect(overwritten.location == "p. 44")
        #expect(overwritten.note == "Updated elsewhere")
        #expect(overwritten.recordVersion == 2)

        let cascaded = try #require(quotes.first(where: { $0.id == quoteCascadedDelete }))
        #expect(cascaded.deletedAt != nil)
    }

    @Test("Remote LWW win prunes pending blob upload for superseded local cover")
    func remoteLWWWinPrunesSupersededPendingBlobUpload() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000771"
        let remoteBlobID = "01950000-0000-7000-8000-000000000772"
        let localCoverURL = FileManager.default.temporaryDirectory
            .appending(path: "superseded-cover-\(UUID().uuidString).jpg")
        try Data("local-cover".utf8).write(to: localCoverURL)
        defer { try? FileManager.default.removeItem(at: localCoverURL) }

        let localTime = Self.baseTime
        let remoteTime = Self.baseTime.addingTimeInterval(120)
        let remoteEnvelope = EncryptedRecordEnvelope(
            entityType: .book,
            updatedAt: remoteTime,
            payload: .book(
                BookRecordPayload(
                    id: bookID,
                    catalogBookID: nil,
                    title: "Remote Authoritative Book",
                    author: "Author",
                    publishedYear: nil,
                    pageCount: 250,
                    currentPage: 50,
                    progressPercent: 20,
                    statusRaw: ReadingStatusValue.reading.rawValue,
                    coverURLString: nil,
                    customCoverBlobID: remoteBlobID,
                    skillNames: [],
                    startedAt: remoteTime,
                    finishedAt: nil,
                    createdAt: localTime
                )
            )
        )
        let remoteRecord = EncryptedRecordDTO(
            recordID: bookID,
            version: 2,
            ciphertext: try remoteEnvelope.encrypt(
                masterKey: Self.masterKey,
                userID: Self.userID,
                recordID: bookID,
                version: 2
            ),
            updatedAt: remoteTime,
            deletedAt: nil,
            syncSeq: 400
        )

        let apiClient = FakeAPIClient(
            pullRecordsHandler: { _, _ in
                PullRecordsPageDTO(
                    nextCursor: 400,
                    hasMore: false,
                    serverTime: remoteTime,
                    records: [remoteRecord]
                )
            },
            initBlobUploadHandler: { _, _ throws(APIError) in
                throw .unavailable("offline during blob upload")
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localTime }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Local Book", author: "Author"),
            coverUpload: BookCoverUploadMutation(userBookID: bookID, localFilePath: localCoverURL.path)
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.finalCursor == 400)
        #expect(report.pendingOutboxCount == 0)
        #expect(!FileManager.default.fileExists(atPath: localCoverURL.path))

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first(where: { $0.id == bookID }))
        #expect(book.customCoverBlobID == remoteBlobID)
        #expect(book.customCoverLocalPath == nil)
    }

    @Test("Remote Ask My Notes threads and messages resolve LWW conflicts, thread tombstones, and book cascades")
    func remoteAskNoteThreadAndMessagePullLWWAndCascade() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000840"
        let bookB = "01950000-0000-7000-8000-000000000841"
        let threadKeepLocal = "01950000-0000-7000-8000-000000000830"
        let threadRemoteRenamed = "01950000-0000-7000-8000-000000000831"
        let threadRemoteTombstoned = "01950000-0000-7000-8000-000000000832"
        let threadBookBCascaded = "01950000-0000-7000-8000-000000000833"
        let msgKeepLocal = "01950000-0000-7000-8000-000000000842"
        let msgRemoteWins = "01950000-0000-7000-8000-000000000843"
        let msgRemoteTombstone = "01950000-0000-7000-8000-000000000844"
        let msgCascadedDelete = "01950000-0000-7000-8000-000000000845"
        let msgThreadTombstoneCascaded = "01950000-0000-7000-8000-000000000847"

        let localTime = Self.baseTime.addingTimeInterval(30)
        let olderRemoteTime = Self.baseTime.addingTimeInterval(10)
        let newerRemoteTime = Self.baseTime.addingTimeInterval(90)

        let recThreadKeepLocalOlder = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteThread,
                updatedAt: olderRemoteTime,
                payload: .askNoteThread(
                    AskNoteThreadRecordPayload(
                        id: threadKeepLocal,
                        userBookID: bookA,
                        title: "Stale remote thread title",
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: threadKeepLocal,
            version: 2,
            syncSeq: 500
        )
        let recThreadRemoteRenamed = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteThread,
                updatedAt: newerRemoteTime,
                payload: .askNoteThread(
                    AskNoteThreadRecordPayload(
                        id: threadRemoteRenamed,
                        userBookID: bookA,
                        title: "Authoritative remote thread title",
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: threadRemoteRenamed,
            version: 2,
            syncSeq: 501
        )
        let recThreadTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .askNoteThread, deletedAt: newerRemoteTime),
            recordID: threadRemoteTombstoned,
            version: 2,
            syncSeq: 502,
            deletedAt: newerRemoteTime
        )
        let recRemoteOlder = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: olderRemoteTime,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: msgKeepLocal,
                        userBookID: bookA,
                        threadID: threadKeepLocal,
                        roleRaw: ChatRoleValue.assistant.rawValue,
                        text: "Stale remote answer",
                        createdAt: Self.baseTime
                    )
                )
            ),
            recordID: msgKeepLocal,
            version: 2,
            syncSeq: 503
        )
        let recRemoteNewer = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: newerRemoteTime,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: msgRemoteWins,
                        userBookID: bookA,
                        threadID: threadRemoteRenamed,
                        roleRaw: ChatRoleValue.assistant.rawValue,
                        text: "Authoritative remote answer",
                        directQuotes: [AskBookNotesQuote(noteID: "note-1", quote: "Remote verbatim quote")],
                        relatedNoteIDs: ["note-1", "note-2"],
                        insufficientNotes: true,
                        createdAt: Self.baseTime.addingTimeInterval(5)
                    )
                )
            ),
            recordID: msgRemoteWins,
            version: 2,
            syncSeq: 504
        )
        let recRemoteTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .askNoteMessage, deletedAt: newerRemoteTime),
            recordID: msgRemoteTombstone,
            version: 2,
            syncSeq: 505,
            deletedAt: newerRemoteTime
        )
        let recBookBTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .book, deletedAt: newerRemoteTime),
            recordID: bookB,
            version: 2,
            syncSeq: 506,
            deletedAt: newerRemoteTime
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { _ throws(APIError) in
                throw .unavailable("offline during push")
            },
            pullRecordsHandler: { _, _ in
                PullRecordsPageDTO(
                    nextCursor: 506,
                    hasMore: false,
                    serverTime: newerRemoteTime,
                    records: [
                        recThreadKeepLocalOlder,
                        recThreadRemoteRenamed,
                        recThreadTombstone,
                        recRemoteOlder,
                        recRemoteNewer,
                        recRemoteTombstone,
                        recBookBTombstone,
                    ]
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localTime }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))
        _ = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                threadID: threadKeepLocal,
                initialThreadTitle: "Newer local thread title",
                questionMessageID: msgKeepLocal,
                question: "Newer local question",
                questionCreatedAt: localTime,
                answerMessageID: msgRemoteTombstone,
                result: AskBookNotesResult(
                    answer: "Answer to be tombstoned",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                ),
                answerCreatedAt: localTime.addingTimeInterval(1)
            )
        )
        _ = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                threadID: threadRemoteTombstoned,
                questionMessageID: msgThreadTombstoneCascaded,
                question: "Thread tombstone child question",
                questionCreatedAt: Self.baseTime,
                answerMessageID: "01950000-0000-7000-8000-000000000848",
                result: AskBookNotesResult(
                    answer: "Thread tombstone child answer",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                ),
                answerCreatedAt: Self.baseTime.addingTimeInterval(1)
            )
        )
        _ = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookB,
                threadID: threadBookBCascaded,
                questionMessageID: "01950000-0000-7000-8000-000000000846",
                question: "Book B question",
                questionCreatedAt: Self.baseTime,
                answerMessageID: msgCascadedDelete,
                result: AskBookNotesResult(
                    answer: "Child answer on book B",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                ),
                answerCreatedAt: Self.baseTime.addingTimeInterval(1)
            )
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.finalCursor == 506)

        let readContext = ModelContext(container)
        let threads = try readContext.fetch(FetchDescriptor<LocalAskNoteThread>())
        let keptThread = try #require(threads.first(where: { $0.id == threadKeepLocal }))
        #expect(keptThread.title == "Newer local thread title")
        #expect(keptThread.deletedAt == nil)

        let renamedThread = try #require(threads.first(where: { $0.id == threadRemoteRenamed }))
        #expect(renamedThread.title == "Authoritative remote thread title")
        #expect(renamedThread.deletedAt == nil)
        #expect(renamedThread.recordVersion == 2)

        let remoteTombstonedThread = try #require(threads.first(where: { $0.id == threadRemoteTombstoned }))
        #expect(remoteTombstonedThread.deletedAt != nil)

        let bookBCascadedThread = try #require(threads.first(where: { $0.id == threadBookBCascaded }))
        #expect(bookBCascadedThread.deletedAt != nil)

        let messages = try readContext.fetch(FetchDescriptor<LocalAskNoteMessage>())

        let kept = try #require(messages.first(where: { $0.id == msgKeepLocal }))
        #expect(kept.text == "Newer local question")
        #expect(kept.threadID == threadKeepLocal)
        #expect(kept.deletedAt == nil)

        let remoteApplied = try #require(messages.first(where: { $0.id == msgRemoteWins }))
        #expect(remoteApplied.threadID == threadRemoteRenamed)
        #expect(remoteApplied.role == .assistant)
        #expect(remoteApplied.text == "Authoritative remote answer")
        #expect(remoteApplied.directQuotes == [AskBookNotesQuote(noteID: "note-1", quote: "Remote verbatim quote")])
        #expect(remoteApplied.relatedNoteIDs == ["note-1", "note-2"])
        #expect(remoteApplied.insufficientNotes)
        #expect(remoteApplied.createdAt == Self.baseTime.addingTimeInterval(5))
        #expect(remoteApplied.recordVersion == 2)

        let tombstoned = try #require(messages.first(where: { $0.id == msgRemoteTombstone }))
        #expect(tombstoned.deletedAt != nil)

        let threadCascadedMsg = try #require(messages.first(where: { $0.id == msgThreadTombstoneCascaded }))
        #expect(threadCascadedMsg.deletedAt != nil)

        let cascaded = try #require(messages.first(where: { $0.id == msgCascadedDelete }))
        #expect(cascaded.deletedAt != nil)
    }

    @Test("Out-of-order thread tombstones block older messages without suppressing strictly newer messages")
    func outOfOrderThreadTombstonePlaceholderMerge() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000860"
        let bookB = "01950000-0000-7000-8000-000000000861"
        let threadA = "01950000-0000-7000-8000-000000000862"
        let threadB = "01950000-0000-7000-8000-000000000863"
        let msgOlderThanTombstone = "01950000-0000-7000-8000-000000000864"
        let msgPostTombstone = "01950000-0000-7000-8000-000000000865"
        let msgExistingPreTombstoneB = "01950000-0000-7000-8000-000000000866"
        let msgExistingPostTombstoneB = "01950000-0000-7000-8000-000000000867"

        let preTime = Self.baseTime.addingTimeInterval(20)
        let tombstoneTime = Self.baseTime.addingTimeInterval(50)
        let postTime = Self.baseTime.addingTimeInterval(90)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookA, title: "Book A", author: "Author A", updatedAt: Self.baseTime))
        seedContext.insert(LocalBook(id: bookB, title: "Book B", author: "Author B", updatedAt: Self.baseTime))
        seedContext.insert(
            LocalAskNoteThread(
                id: threadB,
                userBookID: bookB,
                title: "Thread B",
                createdAt: preTime,
                updatedAt: preTime
            )
        )
        seedContext.insert(
            LocalAskNoteMessage(
                id: msgExistingPreTombstoneB,
                userBookID: bookB,
                threadID: threadB,
                role: .user,
                text: "Older message on B",
                createdAt: preTime,
                updatedAt: preTime
            )
        )
        seedContext.insert(
            LocalAskNoteMessage(
                id: msgExistingPostTombstoneB,
                userBookID: bookB,
                threadID: threadB,
                role: .user,
                text: "Post-tombstone message on B",
                createdAt: postTime,
                updatedAt: postTime
            )
        )
        try seedContext.save()

        let tombstoneThreadA = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .askNoteThread, deletedAt: tombstoneTime),
            recordID: threadA,
            version: 2,
            syncSeq: 601,
            deletedAt: tombstoneTime
        )
        let tombstoneThreadB = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .askNoteThread, deletedAt: tombstoneTime),
            recordID: threadB,
            version: 2,
            syncSeq: 602,
            deletedAt: tombstoneTime
        )
        let remoteOlderMsgA = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: preTime,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: msgOlderThanTombstone,
                        userBookID: bookA,
                        threadID: threadA,
                        roleRaw: ChatRoleValue.user.rawValue,
                        text: "Stale question before delete",
                        createdAt: preTime
                    )
                )
            ),
            recordID: msgOlderThanTombstone,
            version: 1,
            syncSeq: 603
        )
        let remoteNewerMsgA = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: postTime,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: msgPostTombstone,
                        userBookID: bookA,
                        threadID: threadA,
                        roleRaw: ChatRoleValue.user.rawValue,
                        text: "Follow-up after remote delete",
                        createdAt: postTime
                    )
                )
            ),
            recordID: msgPostTombstone,
            version: 2,
            syncSeq: 604
        )

        let apiClient = FakeAPIClient(
            pullRecordsHandler: { cursor, _ in
                if cursor < 602 {
                    return PullRecordsPageDTO(
                        nextCursor: 602,
                        hasMore: false,
                        serverTime: tombstoneTime,
                        records: [tombstoneThreadA, tombstoneThreadB]
                    )
                }
                return PullRecordsPageDTO(
                    nextCursor: 604,
                    hasMore: false,
                    serverTime: postTime,
                    records: [remoteOlderMsgA, remoteNewerMsgA]
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { postTime }
        )

        let firstSync = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstSync.finalCursor == 602)

        let midContext = ModelContext(container)
        let placeholderThreadA = try #require(
            try midContext.fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == threadA }
        )
        #expect(placeholderThreadA.deletedAt == tombstoneTime)
        #expect(placeholderThreadA.userBookID.isEmpty)

        let midMessagesB = try midContext.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(midMessagesB.first { $0.id == msgExistingPreTombstoneB }?.deletedAt == tombstoneTime)
        #expect(midMessagesB.first { $0.id == msgExistingPostTombstoneB }?.deletedAt == nil)

        let secondSync = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondSync.finalCursor == 604)

        let finalContext = ModelContext(container)
        let finalMessages = try finalContext.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(finalMessages.first { $0.id == msgOlderThanTombstone }?.deletedAt == tombstoneTime)
        #expect(finalMessages.first { $0.id == msgPostTombstone }?.deletedAt == nil)

        let updatedThreadA = try #require(
            try finalContext.fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == threadA }
        )
        #expect(updatedThreadA.userBookID == bookA)
        #expect(updatedThreadA.deletedAt == tombstoneTime)

        // Wrong book still fails closed while owning book can rename a post-tombstone chat.
        await #expect(throws: APIError.notFound("Chat not found locally.")) {
            _ = try await engine.renameAskBookNotesThreadLocally(
                userBookID: bookB,
                threadID: threadA,
                title: "Cross-book steal"
            )
        }
        let revivedID = try await engine.renameAskBookNotesThreadLocally(
            userBookID: bookA,
            threadID: threadA,
            title: "Revived thread"
        )
        #expect(revivedID == threadA)

        let revivedThread = try #require(
            try ModelContext(container).fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == threadA }
        )
        #expect(revivedThread.deletedAt == nil)
        #expect(revivedThread.title == "Revived thread")
    }

    @Test("Remote note tombstone prunes reflection themes locally without enqueuing a reflection upsert")
    func remoteNoteTombstonePrunesThemesLocallyOnly() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000950"
        let noteDeleteID = "01950000-0000-7000-8000-000000000951"
        let noteKeepID = "01950000-0000-7000-8000-000000000952"
        let reflectionID = "01950000-0000-7000-8000-000000000953"
        let reflectionTime = Self.baseTime
        let tombstoneTime = Self.baseTime.addingTimeInterval(60)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
        seedContext.insert(
            LocalNote(
                id: noteDeleteID,
                userBookID: bookID,
                kind: .text,
                content: "Deleted note.",
                transcriptionStatus: .ready,
                createdAt: reflectionTime,
                updatedAt: reflectionTime,
                syncSeq: 700,
                recordVersion: 1
            )
        )
        seedContext.insert(
            LocalNote(
                id: noteKeepID,
                userBookID: bookID,
                kind: .text,
                content: "Kept note.",
                transcriptionStatus: .ready,
                createdAt: reflectionTime,
                updatedAt: reflectionTime,
                syncSeq: 701,
                recordVersion: 1
            )
        )
        seedContext.insert(
            LocalReflection(
                id: reflectionID,
                userBookID: bookID,
                version: 1,
                status: .ready,
                whatStayed: "Summary",
                usesStructuredThemes: true,
                themes: [
                    ReflectionTheme(
                        id: "theme-drop",
                        title: "Single deleted source",
                        headline: "Should disappear.",
                        sourceNoteIDs: [noteDeleteID]
                    ),
                    ReflectionTheme(
                        id: "theme-keep",
                        title: "Shared source",
                        headline: "Should stay.",
                        sourceNoteIDs: [noteDeleteID, noteKeepID]
                    ),
                ],
                generatedAt: reflectionTime,
                stale: false,
                updatedAt: reflectionTime,
                syncSeq: 702,
                recordVersion: 1
            )
        )
        try seedContext.save()

        let remoteNoteTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .note, deletedAt: tombstoneTime),
            recordID: noteDeleteID,
            version: 2,
            syncSeq: 703,
            deletedAt: tombstoneTime
        )
        let apiClient = FakeAPIClient(
            pullRecordsHandler: { cursor, _ in
                guard cursor < 703 else {
                    return PullRecordsPageDTO(nextCursor: cursor, hasMore: false, serverTime: tombstoneTime)
                }
                return PullRecordsPageDTO(
                    nextCursor: 703,
                    hasMore: false,
                    serverTime: tombstoneTime,
                    records: [remoteNoteTombstone]
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { tombstoneTime }
        )

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let updatedReflection = try #require(
            try readContext.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == reflectionID })
        )
        #expect(updatedReflection.themes.map(\.id) == ["theme-keep"])
        #expect(updatedReflection.stale == true)
        #expect(updatedReflection.updatedAt == reflectionTime)
        let outboxEntries = try readContext.fetch(FetchDescriptor<LocalOutboxEntry>())
        #expect(outboxEntries.filter { $0.entityTypeRaw == OutboxEntityType.reflection.rawValue }.isEmpty)
    }

    @Test(
        "Remote reflect_answer syncs LWW, book tombstone cascades, and out-of-order reflection keeps unpulled note themes"
    )
    func remoteReflectAnswerAndOutOfOrderReflection() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000960"
        let bookB = "01950000-0000-7000-8000-000000000961"
        let answerKeepLocal = "01950000-0000-7000-8000-000000000962"
        let answerRemoteNew = "01950000-0000-7000-8000-000000000963"
        let answerCascaded = "01950000-0000-7000-8000-000000000964"
        let tombstonedNoteID = "01950000-0000-7000-8000-000000000965"
        let unpulledNoteID = "01950000-0000-7000-8000-000000000966"
        let reflectionID = "01950000-0000-7000-8000-000000000967"

        let localTime = Self.baseTime.addingTimeInterval(30)
        let olderRemoteTime = Self.baseTime.addingTimeInterval(10)
        let newerRemoteTime = Self.baseTime.addingTimeInterval(90)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookA, title: "Book A", author: "Author A"))
        seedContext.insert(LocalBook(id: bookB, title: "Book B", author: "Author B"))
        seedContext.insert(
            LocalNote(
                id: tombstonedNoteID,
                userBookID: bookA,
                kind: .text,
                content: "Removed note",
                transcriptionStatus: .ready,
                createdAt: Self.baseTime,
                updatedAt: localTime,
                deletedAt: localTime,
                syncSeq: 800,
                recordVersion: 2
            )
        )
        seedContext.insert(
            LocalReflectAnswer(
                id: answerKeepLocal,
                userBookID: bookA,
                question: "Local Q",
                answer: "Local newer answer",
                answeredAt: localTime,
                updatedAt: localTime,
                syncSeq: 801,
                recordVersion: 1
            )
        )
        let pendingOpData = try JSONEncoder().encode(
            OutboxOperation.upsertRecord(entityType: .reflectAnswer, recordID: answerKeepLocal)
        )
        seedContext.insert(
            LocalOutboxEntry(
                id: "01950000-0000-7000-8000-000000000999",
                sequenceOrder: 1,
                idempotencyKey: "reflect-answer-keep-local",
                entityType: .reflectAnswer,
                entityID: answerKeepLocal,
                operationData: pendingOpData,
                createdAt: localTime,
                updatedAt: localTime
            )
        )
        seedContext.insert(
            LocalReflectAnswer(
                id: answerCascaded,
                userBookID: bookB,
                question: "Book B Q",
                answer: "Book B A",
                answeredAt: Self.baseTime,
                updatedAt: Self.baseTime,
                syncSeq: 802,
                recordVersion: 1
            )
        )
        try seedContext.save()

        let remoteOlderAnswer = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .reflectAnswer,
                updatedAt: olderRemoteTime,
                payload: .reflectAnswer(
                    ReflectAnswerRecordPayload(
                        id: answerKeepLocal,
                        userBookID: bookA,
                        question: "Old Q",
                        answer: "Stale remote answer",
                        answeredAt: olderRemoteTime
                    )
                )
            ),
            recordID: answerKeepLocal,
            version: 2,
            syncSeq: 803
        )
        let remoteNewAnswer = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .reflectAnswer,
                updatedAt: newerRemoteTime,
                payload: .reflectAnswer(
                    ReflectAnswerRecordPayload(
                        id: answerRemoteNew,
                        userBookID: bookA,
                        question: "New Q",
                        answer: "Authoritative remote answer",
                        relatedNoteIDs: [unpulledNoteID],
                        answeredAt: newerRemoteTime
                    )
                )
            ),
            recordID: answerRemoteNew,
            version: 2,
            syncSeq: 804
        )
        let remoteBookBTombstone = try Self.encrypt(
            EncryptedRecordEnvelope.tombstone(entityType: .book, deletedAt: newerRemoteTime),
            recordID: bookB,
            version: 2,
            syncSeq: 805,
            deletedAt: newerRemoteTime
        )
        let remoteReflection = try Self.encrypt(
            EncryptedRecordEnvelope(
                entityType: .reflection,
                updatedAt: newerRemoteTime,
                payload: .reflection(
                    ReflectionRecordPayload(
                        id: reflectionID,
                        userBookID: bookA,
                        version: 2,
                        statusRaw: ReflectionStatusValue.ready.rawValue,
                        whatStayed: "Summary",
                        usesStructuredThemes: true,
                        themes: [
                            ReflectionTheme(
                                id: "theme-tombstoned",
                                title: "All sources deleted",
                                headline: "Dropped.",
                                sourceNoteIDs: [tombstonedNoteID]
                            ),
                            ReflectionTheme(
                                id: "theme-unpulled",
                                title: "Note not yet pulled",
                                headline: "Kept.",
                                sourceNoteIDs: [unpulledNoteID]
                            ),
                        ],
                        personalConnectionsAnswerID: answerRemoteNew,
                        generatedAt: newerRemoteTime
                    )
                )
            ),
            recordID: reflectionID,
            version: 2,
            syncSeq: 806
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { _ throws(APIError) in
                throw .unavailable("offline during push")
            },
            pullRecordsHandler: { cursor, _ in
                guard cursor < 806 else {
                    return PullRecordsPageDTO(nextCursor: cursor, hasMore: false, serverTime: newerRemoteTime)
                }
                return PullRecordsPageDTO(
                    nextCursor: 806,
                    hasMore: false,
                    serverTime: newerRemoteTime,
                    records: [remoteOlderAnswer, remoteNewAnswer, remoteBookBTombstone, remoteReflection]
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { newerRemoteTime }
        )

        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let answers = try readContext.fetch(FetchDescriptor<LocalReflectAnswer>())
        #expect(answers.first(where: { $0.id == answerKeepLocal })?.answer == "Local newer answer")
        #expect(answers.first(where: { $0.id == answerRemoteNew })?.answer == "Authoritative remote answer")
        #expect(answers.first(where: { $0.id == answerCascaded })?.deletedAt == newerRemoteTime)

        let pulledReflection = try #require(
            try readContext.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == reflectionID })
        )
        #expect(pulledReflection.themes.map(\.id) == ["theme-unpulled"])
        #expect(pulledReflection.stale == true)
        #expect(pulledReflection.personalConnectionsAnswerID == answerRemoteNew)
    }
}
