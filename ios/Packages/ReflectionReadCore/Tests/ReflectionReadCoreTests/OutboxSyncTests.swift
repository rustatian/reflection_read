import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing

@Suite("Encrypted Outbox Batching, Conflict Resolution, and Local Mutations")
struct OutboxSyncTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private static let userID = "01950000-0000-7000-8000-000000000099"
    private static let masterKey = Data((0..<32).map(UInt8.init))
    private static let credentials = VaultSyncCredentials(userID: userID, masterKey: masterKey)

    @Test("Offline mutations coalesce per record, persist across engine relaunch, and batch-push encrypted records")
    func offlineMutationsCoalescePersistAndBatchPushEncrypted() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient()

        let firstEngine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000101"
        let noteID = "01950000-0000-7000-8000-000000000102"
        let actionID = "01950000-0000-7000-8000-000000000103"

        try await firstEngine.addBookLocally(
            AddBookMutation(
                id: bookID, title: "Give and Take", author: "Adam Grant", pageCount: 320, currentPage: 50,
                status: .reading, skills: ["Leadership"])
        )
        try await firstEngine.updateBookLocally(UpdateBookMutation(id: bookID, currentPage: 108))
        try await firstEngine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: noteID, userBookID: bookID, content: "Strategic giving creates long-term value.",
                createdAt: Self.fixedNow)
        )
        try await firstEngine.createBookActionLocally(
            CreateBookActionMutation(id: actionID, userBookID: bookID, text: "Try give-first in next 1:1", sortOrder: 0)
        )

        // addBook + updateBook coalesced into one upsert for the same book.
        #expect(try await firstEngine.pendingOutboxCount() == 3)

        let relaunchedEngine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )
        let report = try await relaunchedEngine.syncNow(ignoreBackoff: true)

        #expect(report.flushedCount == 3)
        #expect(report.pendingOutboxCount == 0)

        let batches = await apiClient.pushedBatches
        #expect(batches.count == 1)
        #expect(batches[0].count == 3)

        let pushedBookItem = try #require(batches[0].first(where: { $0.recordID == bookID }))
        #expect(pushedBookItem.expectedVersion == 0)
        #expect(pushedBookItem.version == 1)
        #expect(pushedBookItem.deleted == false)

        // Verify server received opaque ciphertext decryptable back to the updated page count (108).
        let decryptedBook = try EncryptedRecordEnvelope.decrypt(
            pushedBookItem.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: bookID,
            version: 1
        )
        if case let .book(payload) = decryptedBook.payload {
            #expect(payload.title == "Give and Take")
            #expect(payload.currentPage == 108)
        } else {
            Issue.record("Expected decrypted book payload")
        }

        let readContext = ModelContext(container)
        let storedBook = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(storedBook.recordVersion == 1)
        #expect(storedBook.syncSeq > 0)
    }

    @Test("Resolves PushRecords optimistic-concurrency conflict when local edit is newer by rebasing and re-pushing")
    func resolvesPushConflictWhenLocalWinsByRebasingVersion() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000201"
        let serverOlderTime = Self.fixedNow
        let localNewerTime = Self.fixedNow.addingTimeInterval(30)

        let serverEnvelope = EncryptedRecordEnvelope(
            entityType: .book,
            updatedAt: serverOlderTime,
            payload: .book(
                BookRecordPayload(
                    id: bookID,
                    title: "Older Server Title",
                    author: "Author",
                    currentPage: 20,
                    statusRaw: ReadingStatusValue.reading.rawValue,
                    createdAt: serverOlderTime
                )
            )
        )
        let serverCiphertext = try serverEnvelope.encrypt(
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: bookID,
            version: 2
        )
        let serverRecord = EncryptedRecordDTO(
            recordID: bookID,
            version: 2,
            ciphertext: serverCiphertext,
            updatedAt: serverOlderTime,
            syncSeq: 55
        )

        let attemptCounter = Mutex<Int>(0)
        let apiClient = FakeAPIClient(pushRecordsHandler: { items in
            let attempt = attemptCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return PushRecordsResultDTO(
                    nextCursor: 55,
                    committed: [],
                    conflicts: [RecordConflictDTO(recordID: bookID, serverRecord: serverRecord)],
                    serverTime: localNewerTime
                )
            }
            let item = items[0]
            return PushRecordsResultDTO(
                nextCursor: 56,
                committed: [
                    EncryptedRecordDTO(
                        recordID: item.recordID,
                        version: item.version,
                        ciphertext: item.ciphertext,
                        updatedAt: localNewerTime,
                        syncSeq: 56
                    )
                ],
                conflicts: [],
                serverTime: localNewerTime
            )
        })

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localNewerTime }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Newer Local Title", author: "Author", currentPage: 150))

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 1)
        #expect(report.pendingOutboxCount == 0)

        let batches = await apiClient.pushedBatches
        #expect(batches.count == 2)
        #expect(batches[0][0].expectedVersion == 0)
        #expect(batches[0][0].version == 1)
        #expect(batches[1][0].expectedVersion == 2)
        #expect(batches[1][0].version == 3)

        let readContext = ModelContext(container)
        let stored = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(stored.title == "Newer Local Title")
        #expect(stored.recordVersion == 3)
    }

    @Test("Resolves PushRecords conflict when server record is newer by adopting server state")
    func resolvesPushConflictWhenServerWins() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000202"
        let localOlderTime = Self.fixedNow
        let serverNewerTime = Self.fixedNow.addingTimeInterval(60)

        let serverEnvelope = EncryptedRecordEnvelope(
            entityType: .book,
            updatedAt: serverNewerTime,
            payload: .book(
                BookRecordPayload(
                    id: bookID,
                    title: "Authoritative Server Title",
                    author: "Author",
                    currentPage: 280,
                    statusRaw: ReadingStatusValue.reading.rawValue,
                    createdAt: localOlderTime
                )
            )
        )
        let serverCiphertext = try serverEnvelope.encrypt(
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: bookID,
            version: 4
        )
        let serverRecord = EncryptedRecordDTO(
            recordID: bookID,
            version: 4,
            ciphertext: serverCiphertext,
            updatedAt: serverNewerTime,
            syncSeq: 80
        )

        let apiClient = FakeAPIClient(pushRecordsHandler: { _ in
            PushRecordsResultDTO(
                nextCursor: 80,
                committed: [],
                conflicts: [RecordConflictDTO(recordID: bookID, serverRecord: serverRecord)],
                serverTime: serverNewerTime
            )
        })

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { localOlderTime }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Stale Local Title", author: "Author", currentPage: 10))
        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 1)
        #expect(report.pendingOutboxCount == 0)

        let readContext = ModelContext(container)
        let stored = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(stored.title == "Authoritative Server Title")
        #expect(stored.currentPage == 280)
        #expect(stored.recordVersion == 4)
    }

    @Test("Deleting a synced book cascades encrypted tombstones for child records and deletes uploaded blobs")
    func deleteBookCascadesTombstonesAndBlobDeletes() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000301"
        let noteID = "01950000-0000-7000-8000-000000000302"
        let quoteID = "01950000-0000-7000-8000-000000000303"
        let askThreadID = "01950000-0000-7000-8000-000000000306"
        let askQuestionID = "01950000-0000-7000-8000-000000000304"
        let askAnswerID = "01950000-0000-7000-8000-000000000305"
        let coverURL = FileManager.default.temporaryDirectory.appending(path: "test-cover-\(UUID().uuidString).jpg")
        try Data("fake-jpeg".utf8).write(to: coverURL)
        defer { try? FileManager.default.removeItem(at: coverURL) }

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"),
            coverUpload: BookCoverUploadMutation(userBookID: bookID, localFilePath: coverURL.path)
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteID, userBookID: bookID, content: "Focus blocks", createdAt: Self.fixedNow)
        )
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteID, userBookID: bookID, text: "Attention is scarce.", location: "p. 19",
                createdAt: Self.fixedNow)
        )
        try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookID,
                threadID: askThreadID,
                questionMessageID: askQuestionID,
                question: "Why protect attention?",
                questionCreatedAt: Self.fixedNow,
                answerMessageID: askAnswerID,
                result: AskBookNotesResult(
                    answer: "Attention is scarce.",
                    directQuotes: [AskBookNotesQuote(noteID: noteID, quote: "Focus blocks")],
                    relatedNoteIDs: [noteID],
                    insufficientNotes: false
                )
            )
        )
        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let coverBlobID = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first?.customCoverBlobID)

        try await engine.deleteBookLocally(bookID: bookID)
        let deleteReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(deleteReport.pendingOutboxCount == 0)
        #expect(await apiClient.deletedBlobIDs == [coverBlobID])

        let lastBatch = try #require(await apiClient.pushedBatches.last)
        let deletedIDs = Set(lastBatch.filter(\.deleted).map(\.recordID))
        #expect(deletedIDs == [bookID, noteID, quoteID, askThreadID, askQuestionID, askAnswerID])
    }

    @Test("saveGeneratedReflectionLocally preserves confirmed and legacy actions without auto-inserting suggestions")
    func saveGeneratedReflectionPreservesUserActions() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000401"
        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Atomic Habits", author: "James Clear"))

        let legacyID = "01950000-0000-7000-8000-000000000402"
        let seedCtx = ModelContext(container)
        seedCtx.insert(
            LocalReflectionAction(
                id: legacyID,
                userBookID: bookID,
                text: "Legacy unconfirmed suggestion",
                isCompleted: false,
                isUserEdited: false,
                confirmationState: .needsReview,
                sortOrder: 0,
                updatedAt: Self.fixedNow
            )
        )
        try seedCtx.save()

        let customID = "01950000-0000-7000-8000-000000000409"
        try await engine.createBookActionLocally(
            CreateBookActionMutation(id: customID, userBookID: bookID, text: "Custom user action", sortOrder: 1)
        )

        let clearOutboxCtx = ModelContext(container)
        for entry in try clearOutboxCtx.fetch(FetchDescriptor<LocalOutboxEntry>()) {
            clearOutboxCtx.delete(entry)
        }
        try clearOutboxCtx.save()

        let firstResult = StatelessReflectionResult(
            whatStayed: "First summary",
            whereStuck: "Distractions",
            ahaMoments: "Systems",
            personalConnections: "Morning routine",
            suggestedActions: ["Ignored AI suggestion"],
            summaryShort: "Short v1"
        )
        _ = try await engine.saveGeneratedReflectionLocally(userBookID: bookID, result: firstResult)

        let secondResult = StatelessReflectionResult(
            whatStayed: "Second summary",
            whereStuck: "Time",
            ahaMoments: "Compounding",
            personalConnections: "Weekly review",
            suggestedActions: ["Another ignored AI suggestion"],
            summaryShort: "Short v2"
        )
        _ = try await engine.saveGeneratedReflectionLocally(userBookID: bookID, result: secondResult)

        let readContext = ModelContext(container)
        let reflections = try readContext.fetch(
            FetchDescriptor<LocalReflection>(predicate: #Predicate { $0.deletedAt == nil }))
        #expect(reflections.map(\.version).sorted() == [1, 2])

        let allActions = try readContext.fetch(
            FetchDescriptor<LocalReflectionAction>(sortBy: [SortDescriptor(\.sortOrder)])
        )
        #expect(allActions.allSatisfy { $0.deletedAt == nil })
        #expect(allActions.map(\.id) == [legacyID, customID])
        #expect(allActions.map(\.text) == ["Legacy unconfirmed suggestion", "Custom user action"])
        #expect(allActions.map(\.confirmationState) == [.needsReview, .confirmed])

        let outboxEntries = try readContext.fetch(FetchDescriptor<LocalOutboxEntry>())
        #expect(outboxEntries.filter { $0.entityTypeRaw == OutboxEntityType.action.rawValue }.isEmpty)
    }

    @Test(
        "enqueueInitialEncryptedMigration resets cursor, drops corrupt legacy outbox rows, and queues existing local records"
    )
    func initialEncryptedMigrationQueuesPreExistingRecords() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let setupContext = ModelContext(container)
        let bookID = "01950000-0000-7000-8000-000000000501"
        let quoteID = "01950000-0000-7000-8000-000000000502"
        let askThreadID = "01950000-0000-7000-8000-000000000504"
        let askMessageID = "01950000-0000-7000-8000-000000000503"
        let reflectAnswerID = "01950000-0000-7000-8000-000000000505"
        setupContext.insert(LocalBook(id: bookID, title: "Legacy Book", author: "Author", updatedAt: Self.fixedNow))
        setupContext.insert(
            LocalQuote(
                id: quoteID, userBookID: bookID, text: "Legacy quote", createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow))
        setupContext.insert(
            LocalAskNoteThread(
                id: askThreadID,
                userBookID: bookID,
                title: "Legacy thread",
                createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        setupContext.insert(
            LocalAskNoteMessage(
                id: askMessageID,
                userBookID: bookID,
                threadID: askThreadID,
                role: .user,
                text: "Legacy question",
                createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        setupContext.insert(
            LocalReflectAnswer(
                id: reflectAnswerID,
                userBookID: bookID,
                question: "Legacy Q?",
                answer: "Legacy A",
                answeredAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        setupContext.insert(LocalReaderProfile(id: "me", displayName: "Valery", updatedAt: Self.fixedNow))
        setupContext.insert(LocalSyncState(cursor: 999))
        setupContext.insert(
            LocalOutboxEntry(
                id: "legacy-entry-1",
                sequenceOrder: 1,
                idempotencyKey: "legacy-key",
                entityType: .book,
                entityID: bookID,
                operationData: Data("{\"legacy_unknown\":true}".utf8)
            )
        )
        try setupContext.save()

        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        try await engine.enqueueInitialEncryptedMigration(userID: Self.userID)
        #expect(try await engine.currentCursor() == 0)
        #expect(try await engine.pendingOutboxCount() == 6)

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 6)
        #expect(report.pendingOutboxCount == 0)

        let firstBatch = await apiClient.pushedBatches.first ?? []
        let pushedIDs = Set(firstBatch.map(\.recordID))
        #expect(pushedIDs == [bookID, quoteID, askThreadID, askMessageID, reflectAnswerID, Self.userID])
        let threadPushIndex = try #require(firstBatch.firstIndex(where: { $0.recordID == askThreadID }))
        let messagePushIndex = try #require(firstBatch.firstIndex(where: { $0.recordID == askMessageID }))
        #expect(threadPushIndex < messagePushIndex)
    }

    @Test("wipeAllLocalData removes SwiftData rows and cached audio, cover, and avatar files")
    func wipeAllLocalDataDeletesLocalMediaFiles() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tmp = FileManager.default.temporaryDirectory
        let audioURL = tmp.appending(path: "wipe-audio-\(UUID().uuidString).m4a")
        let coverURL = tmp.appending(path: "wipe-cover-\(UUID().uuidString).jpg")
        let avatarURL = tmp.appending(path: "wipe-avatar-\(UUID().uuidString).jpg")
        try Data("a".utf8).write(to: audioURL)
        try Data("b".utf8).write(to: coverURL)
        try Data("c".utf8).write(to: avatarURL)

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000601"
        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Book", author: "Author"),
            customCoverLocalPath: coverURL.path
        )
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: "01950000-0000-7000-8000-000000000602",
                userBookID: bookID,
                localAudioPath: audioURL.path,
                audioDurationSec: 5,
                audioSizeBytes: 1,
                waveformPeaks: [0.5],
                createdAt: Self.fixedNow,
                localTranscript: "Transcript"
            )
        )
        try await engine.enqueueAvatarUploadLocally(userID: Self.userID, localFilePath: avatarURL.path)
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: "01950000-0000-7000-8000-000000000603",
                userBookID: bookID,
                text: "Wiped quote",
                createdAt: Self.fixedNow
            )
        )
        try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookID,
                question: "Wiped question?",
                result: AskBookNotesResult(
                    answer: "Wiped answer.",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                )
            )
        )
        try await engine.saveReflectAnswerLocally(
            SaveReflectAnswerMutation(
                id: "01950000-0000-7000-8000-000000000604",
                userBookID: bookID,
                question: "Wiped reflect Q?",
                answer: "Wiped reflect A.",
                answeredAt: Self.fixedNow
            )
        )
        let preWipeContext = ModelContext(container)
        try #require(try preWipeContext.fetch(FetchDescriptor<LocalReflectAnswer>()).count == 1)

        try await engine.wipeAllLocalData()

        #expect(FileManager.default.fileExists(atPath: audioURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: coverURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: avatarURL.path) == false)

        let readContext = ModelContext(container)
        #expect(try readContext.fetch(FetchDescriptor<LocalBook>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalNote>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalQuote>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalAskNoteThread>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalAskNoteMessage>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalReflectAnswer>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).isEmpty)
        #expect(try readContext.fetch(FetchDescriptor<LocalOutboxEntry>()).isEmpty)
    }

    @Test("Pro-required sync push failure preserves pending outbox, continues pulling, and resumes after Pro renewal")
    func proRequiredPausesOutboxWithoutFailingPermanentlyAndResumesOnRenewal() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let allowWrites = Mutex<Bool>(false)
        let expiredProfile = ReaderProfile(
            id: Self.userID,
            entitlement: EntitlementInfo(tier: .free, status: .expired, updatedAt: Self.fixedNow),
            quota: QuotaInfo(voiceMinutesLimit: 5, reflectionsLimit: 2, insightsLimit: 2),
            updatedAt: Self.fixedNow
        )
        let renewedProfile = ReaderProfile(
            id: Self.userID,
            entitlement: EntitlementInfo(
                tier: .pro, status: .active, willRenew: true, updatedAt: Self.fixedNow.addingTimeInterval(60)),
            quota: QuotaInfo(voiceMinutesLimit: 120, reflectionsLimit: 30, insightsLimit: 30),
            updatedAt: Self.fixedNow.addingTimeInterval(60)
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { items throws(APIError) in
                guard allowWrites.withLock({ $0 }) else {
                    throw .proRequired("Reflection Read Pro is required for end-to-end encrypted cloud sync.")
                }
                let committed = items.enumerated().map { index, item in
                    EncryptedRecordDTO(
                        recordID: item.recordID,
                        version: item.version,
                        ciphertext: item.ciphertext,
                        updatedAt: Self.fixedNow.addingTimeInterval(60),
                        deletedAt: item.deleted ? Self.fixedNow.addingTimeInterval(60) : nil,
                        syncSeq: Int64(index + 1)
                    )
                }
                return PushRecordsResultDTO(
                    nextCursor: Int64(committed.count),
                    committed: committed,
                    conflicts: [],
                    serverTime: Self.fixedNow.addingTimeInterval(60)
                )
            },
            pullRecordsHandler: { cursor, _ in
                let activeProfile = allowWrites.withLock { $0 } ? renewedProfile : expiredProfile
                return PullRecordsPageDTO(
                    nextCursor: cursor,
                    hasMore: false,
                    serverTime: activeProfile.updatedAt,
                    records: [],
                    profile: activeProfile,
                    entitlement: activeProfile.entitlement
                )
            }
        )

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: "01950000-0000-7000-8000-000000000777", title: "Local Offline Book", author: "Author")
        )

        // First sync: server rejects PushRecords with .proRequired; outbox stays pending and PullRecords updates local entitlement.
        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.pausedBecauseProRequired == true)
        #expect(firstReport.flushedCount == 0)
        #expect(firstReport.pendingOutboxCount == 1)
        #expect(firstReport.pulledPages == 1)

        // Second sync while still expired skips PushRecords entirely and keeps outbox intact.
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.pausedBecauseProRequired == true)
        #expect(secondReport.pendingOutboxCount == 1)
        #expect(await apiClient.pushedBatches.count == 1)

        // Renew Pro on server: PullRecords refreshes entitlement and immediately resumes flushing the queued book.
        allowWrites.withLock { $0 = true }
        let renewedReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(renewedReport.pausedBecauseProRequired == false)
        #expect(renewedReport.flushedCount == 1)
        #expect(renewedReport.pendingOutboxCount == 0)
        #expect(await apiClient.pushedBatches.count == 2)
    }

    @Test(
        "saveNoteSummaryLocally persists matching summaries, drops stale summaries, and updateNoteLocally clears summaries on content change"
    )
    func noteSummaryLifecycleAndContentMismatchProtection() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let currentNow = Mutex(Self.fixedNow)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { currentNow.withLock { $0 } }
        )

        let bookID = "01950000-0000-7000-8000-000000000801"
        let noteID = "01950000-0000-7000-8000-000000000802"
        let originalContent = "Generosity needs clear boundaries at work."
        let editedContent = "Healthy boundaries protect long-term generosity."
        let summaryTime = Self.fixedNow.addingTimeInterval(120)
        let editTime = Self.fixedNow.addingTimeInterval(240)
        let resummaryTime = Self.fixedNow.addingTimeInterval(360)

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Give and Take", author: "Adam Grant"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteID, userBookID: bookID, content: originalContent, createdAt: Self.fixedNow)
        )

        currentNow.withLock { $0 = summaryTime }
        try await engine.saveNoteSummaryLocally(
            noteID: noteID,
            summary: "  Generosity needs boundaries.  ",
            expectedContent: originalContent
        )

        let readContext = ModelContext(container)
        var note = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(note.aiSummary == "Generosity needs boundaries.")
        #expect(note.updatedAt == summaryTime)
        #expect(note.effectiveContentUpdatedAt == Self.fixedNow)

        // Saving with identical content preserves the existing summary and content timestamp.
        try await engine.updateNoteLocally(noteID: noteID, content: originalContent)
        note = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(note.aiSummary == "Generosity needs boundaries.")
        #expect(note.effectiveContentUpdatedAt == Self.fixedNow)

        // Editing content clears the stale summary and advances contentUpdatedAt.
        currentNow.withLock { $0 = editTime }
        try await engine.updateNoteLocally(noteID: noteID, content: editedContent)
        note = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(note.content == editedContent)
        #expect(note.aiSummary == nil)
        #expect(note.effectiveContentUpdatedAt == editTime)

        // Late summary for the previous content is dropped instead of re-attaching stale text.
        try await engine.saveNoteSummaryLocally(
            noteID: noteID,
            summary: "Stale summary from old text.",
            expectedContent: originalContent
        )
        note = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(note.aiSummary == nil)

        // Summary matching the edited content persists, preserves contentUpdatedAt, and is included in E2EE push payload.
        currentNow.withLock { $0 = resummaryTime }
        try await engine.saveNoteSummaryLocally(
            noteID: noteID,
            summary: "Boundaries sustain generosity.",
            expectedContent: editedContent
        )
        note = try #require(
            try readContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first)
        #expect(note.updatedAt == resummaryTime)
        #expect(note.effectiveContentUpdatedAt == editTime)
        _ = try await engine.syncNow(ignoreBackoff: true)

        let lastBatch = try #require(await apiClient.pushedBatches.last)
        let pushedNoteItem = try #require(lastBatch.first(where: { $0.recordID == noteID }))
        let decrypted = try EncryptedRecordEnvelope.decrypt(
            pushedNoteItem.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: noteID,
            version: pushedNoteItem.version
        )
        guard case let .note(payload) = decrypted.payload else {
            Issue.record("Expected decrypted note payload")
            return
        }
        #expect(payload.content == editedContent)
        #expect(payload.aiSummary == "Boundaries sustain generosity.")
        #expect(payload.contentUpdatedAt == editTime)
    }

    @Test("Quote CRUD encrypts payloads, pushes updates and tombstones, and rejects edits to deleted quotes")
    func quoteLifecycleUpdateDeleteAndMissingUpdateThrows() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let currentNow = Mutex(Self.fixedNow)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { currentNow.withLock { $0 } }
        )

        let bookID = "01950000-0000-7000-8000-000000000901"
        let quoteID = "01950000-0000-7000-8000-000000000902"

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Give and Take", author: "Adam Grant"))
        try await engine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteID,
                userBookID: bookID,
                text: "Generosity creates value.",
                location: "p. 112",
                note: "Chapter 4",
                createdAt: Self.fixedNow
            )
        )

        currentNow.withLock { $0 = Self.fixedNow.addingTimeInterval(60) }
        try await engine.updateQuoteLocally(
            UpdateQuoteMutation(
                id: quoteID,
                text: "Generosity creates value not only for others, but also for ourselves.",
                location: "p. 112",
                note: nil
            )
        )
        let pushReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(pushReport.pendingOutboxCount == 0)

        let firstBatch = try #require(await apiClient.pushedBatches.last)
        let pushedQuote = try #require(firstBatch.first(where: { $0.recordID == quoteID }))
        #expect(pushedQuote.deleted == false)
        let decrypted = try EncryptedRecordEnvelope.decrypt(
            pushedQuote.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: quoteID,
            version: pushedQuote.version
        )
        guard case let .quote(payload) = decrypted.payload else {
            Issue.record("Expected decrypted quote payload")
            return
        }
        #expect(payload.text == "Generosity creates value not only for others, but also for ourselves.")
        #expect(payload.location == "p. 112")
        #expect(payload.note == nil)

        currentNow.withLock { $0 = Self.fixedNow.addingTimeInterval(120) }
        try await engine.deleteQuoteLocally(quoteID: quoteID)
        let deleteReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(deleteReport.pendingOutboxCount == 0)
        let tombstoneBatch = try #require(await apiClient.pushedBatches.last)
        #expect(tombstoneBatch.contains(where: { $0.recordID == quoteID && $0.deleted }))

        let missingError = await #expect(throws: APIError.self) {
            try await engine.updateQuoteLocally(
                UpdateQuoteMutation(id: quoteID, text: "Edit after delete", location: nil, note: nil)
            )
        }
        if case .notFound = missingError {
            // Expected missing quote error.
        } else {
            Issue.record("Expected .notFound, got \(String(describing: missingError))")
        }
    }

    @Test("Permanent blob upload failure keeps target record blocked across subsequent syncNow passes")
    func permanentBlobUploadFailureKeepsTargetRecordBlockedAcrossSyncPasses() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000801"
        let missingCoverPath = FileManager.default.temporaryDirectory
            .appending(path: "missing-cover-\(UUID().uuidString).jpg").path

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Dangling Cover Guard", author: "Author"),
            coverUpload: BookCoverUploadMutation(userBookID: bookID, localFilePath: missingCoverPath)
        )

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 0)
        #expect(await apiClient.pushedBatches.isEmpty)

        // Second pass must still keep the book blocked so its dangling customCoverBlobID is never pushed.
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 0)
        #expect(await apiClient.pushedBatches.isEmpty)
    }

    @Test("Conflict decryption failure leaves modelContext unmutated for committed records in the same batch")
    func conflictDecryptionFailureLeavesBatchUnmutated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-000000000811"
        let bookB = "01950000-0000-7000-8000-000000000812"
        let apiClient = FakeAPIClient(
            pushRecordsHandler: { items in
                let committedA = items.first(where: { $0.recordID == bookA }).map {
                    EncryptedRecordDTO(
                        recordID: $0.recordID,
                        version: $0.version,
                        ciphertext: $0.ciphertext,
                        updatedAt: Self.fixedNow,
                        deletedAt: nil,
                        syncSeq: 10
                    )
                }
                let corruptConflict = RecordConflictDTO(
                    recordID: bookB,
                    serverRecord: EncryptedRecordDTO(
                        recordID: bookB,
                        version: 2,
                        ciphertext: Data(repeating: 0xAA, count: 64),
                        updatedAt: Self.fixedNow,
                        deletedAt: nil,
                        syncSeq: 11
                    )
                )
                return PushRecordsResultDTO(
                    nextCursor: 11,
                    committed: committedA.map { [$0] } ?? [],
                    conflicts: [corruptConflict],
                    serverTime: Self.fixedNow
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))

        let syncError = await #expect(throws: APIError.self) {
            _ = try await engine.syncNow(ignoreBackoff: true)
        }
        if case .failedPrecondition = syncError {
            // Expected decryption error.
        } else {
            Issue.record("Expected .failedPrecondition, got \(String(describing: syncError))")
        }

        // Neither bookA's version nor its outbox entry should be committed or left dirty in SyncEngine.
        #expect(try await engine.pendingOutboxCount() == 2)
        let readContext = ModelContext(container)
        let storedA = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first(where: { $0.id == bookA }))
        #expect(storedA.recordVersion == 0)
    }

    @Test("cancelLibrarySync prevents a resumed syncNow from overlapping an unwinding pass")
    func cancelLibrarySyncWaitsForInFlightPassToUnwindBeforeNextSync() async throws {
        struct PushTracker: Sendable {
            var active = 0
            var maxConcurrent = 0
            var calls = 0
            var releaseContinuation: CheckedContinuation<Void, Never>?
            var releaseRequested = false
        }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000821"
        let tracker = Mutex(PushTracker())
        let (firstStartedStream, firstStarted) = AsyncStream<Void>.makeStream()

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { items in
                let callNumber = tracker.withLock { state -> Int in
                    state.calls += 1
                    state.active += 1
                    state.maxConcurrent = max(state.maxConcurrent, state.active)
                    return state.calls
                }
                defer { tracker.withLock { $0.active -= 1 } }

                if callNumber == 1 {
                    firstStarted.yield()
                    firstStarted.finish()
                    await withCheckedContinuation { continuation in
                        let shouldResume = tracker.withLock { state -> Bool in
                            if state.releaseRequested { return true }
                            state.releaseContinuation = continuation
                            return false
                        }
                        if shouldResume {
                            continuation.resume()
                        }
                    }
                }
                let committed = items.enumerated().map { index, item in
                    EncryptedRecordDTO(
                        recordID: item.recordID,
                        version: item.version,
                        ciphertext: item.ciphertext,
                        updatedAt: Self.fixedNow,
                        deletedAt: item.deleted ? Self.fixedNow : nil,
                        syncSeq: Int64(callNumber * 10 + index + 1)
                    )
                }
                return PushRecordsResultDTO(
                    nextCursor: Int64(callNumber * 10 + committed.count),
                    committed: committed,
                    conflicts: [],
                    serverTime: Self.fixedNow
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Concurrent Sync", author: "Author"))

        let firstSync = Task {
            try await engine.syncNow(ignoreBackoff: true)
        }
        for await _ in firstStartedStream {
            break
        }

        await engine.cancelLibrarySync()
        let resumedSync = Task {
            try await engine.syncNow(ignoreBackoff: true)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(tracker.withLock { $0.calls } == 1)
        #expect(tracker.withLock { $0.maxConcurrent } == 1)

        let continuation = tracker.withLock { state -> CheckedContinuation<Void, Never>? in
            state.releaseRequested = true
            let cont = state.releaseContinuation
            state.releaseContinuation = nil
            return cont
        }
        continuation?.resume()

        await #expect(throws: APIError.cancelled) {
            _ = try await firstSync.value
        }
        let resumedReport = try await resumedSync.value
        #expect(resumedReport.flushedCount == 1)
        #expect(resumedReport.pendingOutboxCount == 0)
        #expect(tracker.withLock { $0.maxConcurrent } == 1)
        #expect(tracker.withLock { $0.calls } == 2)
    }

    @Test("Saves book note threads with ordered timestamps, title derivation, and cross-book isolation")
    func savesAskBookNotesThreadsWithOrderingAndBookIsolation() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookA = "01950000-0000-7000-8000-000000000901"
        let bookB = "01950000-0000-7000-8000-000000000902"
        let deletedBook = "01950000-0000-7000-8000-000000000903"
        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))
        try await engine.addBookLocally(AddBookMutation(id: deletedBook, title: "Deleted", author: "Author"))
        try await engine.deleteBookLocally(bookID: deletedBook)

        // Missing and deleted books fail closed without inserting messages or threads.
        await #expect(throws: APIError.notFound("Book not found locally.")) {
            _ = try await engine.saveAskBookNotesExchangeLocally(
                SaveAskBookNotesExchangeMutation(
                    userBookID: deletedBook,
                    question: "Should fail?",
                    result: AskBookNotesResult(
                        answer: "No",
                        directQuotes: [],
                        relatedNoteIDs: [],
                        insufficientNotes: false
                    )
                )
            )
        }

        // Question timestamp later than engine.now() still guarantees answerCreatedAt > questionCreatedAt
        // and derives thread title from the first question.
        let threadA1 = "01950000-0000-7000-8000-000000000910"
        let futureQuestionTime = Self.fixedNow.addingTimeInterval(10)
        let exchangeA1 = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                threadID: threadA1,
                questionMessageID: "01950000-0000-7000-8000-000000000911",
                question: "  Book A first question \n",
                questionCreatedAt: futureQuestionTime,
                answerMessageID: "01950000-0000-7000-8000-000000000912",
                result: AskBookNotesResult(
                    answer: "Book A first answer",
                    directQuotes: [AskBookNotesQuote(noteID: "note-a1", quote: "Verbatim quote")],
                    relatedNoteIDs: ["note-a1"],
                    insufficientNotes: false
                )
            )
        )
        #expect(exchangeA1.answerCreatedAt > exchangeA1.questionCreatedAt)
        #expect(exchangeA1.threadID == threadA1)
        #expect(exchangeA1.threadTitle == "Book A first question")

        // Reusing another book's threadID fails closed without reassigning the thread.
        await #expect(throws: APIError.notFound("Chat not found locally.")) {
            _ = try await engine.saveAskBookNotesExchangeLocally(
                SaveAskBookNotesExchangeMutation(
                    userBookID: bookB,
                    threadID: threadA1,
                    question: "Cross-book thread hijack?",
                    result: AskBookNotesResult(
                        answer: "No",
                        directQuotes: [],
                        relatedNoteIDs: [],
                        insufficientNotes: false
                    )
                )
            )
        }

        _ = try await engine.syncNow(ignoreBackoff: true)
        let pushedBatch = try #require(await apiClient.pushedBatches.last)
        let threadA1Idx = try #require(pushedBatch.firstIndex(where: { $0.recordID == threadA1 }))
        let msgA1Idx = try #require(pushedBatch.firstIndex(where: { $0.recordID == exchangeA1.questionMessageID }))
        #expect(threadA1Idx < msgA1Idx)

        let threadA1Record = try #require(
            try ModelContext(container).fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == threadA1 }
        )
        #expect(threadA1Record.userBookID == bookA)
    }

    @Test("Adopts legacy unthreaded chat messages on follow-up exchange or direct rename")
    func adoptsLegacyAskNoteMessagesDeterministically() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookA = "01950000-0000-7000-8000-000000000931"
        let bookB = "01950000-0000-7000-8000-000000000932"
        let bookEmpty = "01950000-0000-7000-8000-000000000933"
        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))
        try await engine.addBookLocally(AddBookMutation(id: bookEmpty, title: "Empty", author: "Author"))

        let seedContext = ModelContext(container)
        let legacyMsgA = "01950000-0000-7000-8000-000000000941"
        let legacyMsgB = "01950000-0000-7000-8000-000000000942"
        let legacyTime = Self.fixedNow.addingTimeInterval(-3600)
        seedContext.insert(
            LocalAskNoteMessage(
                id: legacyMsgA,
                userBookID: bookA,
                threadID: nil,
                role: .user,
                text: "Legacy question before V6",
                createdAt: legacyTime,
                updatedAt: legacyTime
            )
        )
        seedContext.insert(
            LocalAskNoteMessage(
                id: legacyMsgB,
                userBookID: bookB,
                threadID: nil,
                role: .user,
                text: "Legacy Book B question",
                createdAt: legacyTime,
                updatedAt: legacyTime
            )
        )
        try seedContext.save()

        let adoptedExchange = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                adoptLegacyMessages: true,
                questionMessageID: "01950000-0000-7000-8000-000000000943",
                question: "Follow up on legacy chat",
                questionCreatedAt: Self.fixedNow,
                answerMessageID: "01950000-0000-7000-8000-000000000944",
                result: AskBookNotesResult(
                    answer: "Legacy follow-up answer",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                )
            )
        )
        let expectedLegacyIDBookA = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookA)
        #expect(adoptedExchange.threadID == expectedLegacyIDBookA)
        #expect(adoptedExchange.threadTitle == "Legacy question before V6")

        let renamedLegacyIDBookB = try await engine.renameAskBookNotesThreadLocally(
            userBookID: bookB,
            threadID: nil,
            title: "  Legacy Book B\nNotes  "
        )
        let expectedLegacyIDBookB = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookB)
        #expect(renamedLegacyIDBookB == expectedLegacyIDBookB)

        await #expect(throws: APIError.notFound("Chat not found locally.")) {
            _ = try await engine.renameAskBookNotesThreadLocally(
                userBookID: bookEmpty,
                threadID: nil,
                title: "No legacy messages"
            )
        }

        let checkContext = ModelContext(container)
        let allMessages = try checkContext.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(allMessages.first { $0.id == legacyMsgA }?.threadID == expectedLegacyIDBookA)
        #expect(allMessages.first { $0.id == legacyMsgB }?.threadID == expectedLegacyIDBookB)

        let threadB = try #require(
            try checkContext.fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == expectedLegacyIDBookB }
        )
        #expect(threadB.title == "Legacy Book B Notes")
        #expect(threadB.userBookID == bookB)
        #expect(threadB.createdAt == legacyTime)
    }

    @Test("Renames and deletes Ask My Notes threads without affecting sibling chats")
    func renamesAndDeletesAskNoteThreadsPerThread() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookA = "01950000-0000-7000-8000-000000000951"
        let bookB = "01950000-0000-7000-8000-000000000952"
        let threadA1 = "01950000-0000-7000-8000-000000000960"
        let threadA2 = "01950000-0000-7000-8000-000000000961"
        let threadB1 = "01950000-0000-7000-8000-000000000962"
        try await engine.addBookLocally(AddBookMutation(id: bookA, title: "Book A", author: "Author A"))
        try await engine.addBookLocally(AddBookMutation(id: bookB, title: "Book B", author: "Author B"))

        let exchangeA1 = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                threadID: threadA1,
                questionMessageID: "01950000-0000-7000-8000-000000000963",
                question: "Book A topic one",
                questionCreatedAt: Self.fixedNow,
                answerMessageID: "01950000-0000-7000-8000-000000000964",
                result: AskBookNotesResult(
                    answer: "Book A answer one",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                )
            )
        )
        let exchangeA2 = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookA,
                threadID: threadA2,
                questionMessageID: "01950000-0000-7000-8000-000000000965",
                question: "Book A topic two",
                questionCreatedAt: Self.fixedNow,
                answerMessageID: "01950000-0000-7000-8000-000000000966",
                result: AskBookNotesResult(
                    answer: "Book A answer two",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                )
            )
        )
        let exchangeB = try await engine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookB,
                threadID: threadB1,
                questionMessageID: "01950000-0000-7000-8000-000000000967",
                question: "Book B topic",
                questionCreatedAt: Self.fixedNow,
                answerMessageID: "01950000-0000-7000-8000-000000000968",
                result: AskBookNotesResult(
                    answer: "Book B answer",
                    directQuotes: [],
                    relatedNoteIDs: [],
                    insufficientNotes: false
                )
            )
        )

        await #expect(
            throws: APIError.invalidArgument(AskMyNotesThreadTitle.ValidationError.empty.localizedDescription)
        ) {
            try await engine.renameAskBookNotesThreadLocally(userBookID: bookA, threadID: threadA2, title: "   ")
        }
        await #expect(throws: APIError.notFound("Chat not found locally.")) {
            try await engine.renameAskBookNotesThreadLocally(userBookID: bookB, threadID: threadA2, title: "Wrong book")
        }

        let renamedID = try await engine.renameAskBookNotesThreadLocally(
            userBookID: bookA,
            threadID: threadA2,
            title: "  Leadership habits\nnotes  "
        )
        #expect(renamedID == threadA2)

        let renameContext = ModelContext(container)
        let renamedThread = try #require(
            try renameContext.fetch(FetchDescriptor<LocalAskNoteThread>()).first { $0.id == threadA2 }
        )
        let threadA2Outbox = try #require(
            try renameContext.fetch(FetchDescriptor<LocalOutboxEntry>()).first { $0.entityID == threadA2 }
        )
        #expect(threadA2Outbox.updatedAt == renamedThread.updatedAt)

        _ = try await engine.syncNow(ignoreBackoff: true)

        try await engine.deleteAskBookNotesThreadLocally(userBookID: bookA, threadID: threadA1)
        await #expect(throws: APIError.notFound("Chat not found locally.")) {
            _ = try await engine.renameAskBookNotesThreadLocally(
                userBookID: bookA,
                threadID: threadA1,
                title: "Cannot rename deleted chat"
            )
        }

        let deleteReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(deleteReport.pendingOutboxCount == 0)

        let deleteBatch = try #require(await apiClient.pushedBatches.last)
        let deletedIDs = Set(deleteBatch.filter(\.deleted).map(\.recordID))
        #expect(deletedIDs == [threadA1, exchangeA1.questionMessageID, exchangeA1.answerMessageID])

        let readContext = ModelContext(container)
        let activeThreads = try readContext.fetch(
            FetchDescriptor<LocalAskNoteThread>(predicate: #Predicate { $0.deletedAt == nil })
        )
        #expect(Set(activeThreads.map(\.id)) == [threadA2, threadB1])
        #expect(activeThreads.first(where: { $0.id == threadA2 })?.title == "Leadership habits notes")

        let activeMessages = try readContext.fetch(
            FetchDescriptor<LocalAskNoteMessage>(predicate: #Predicate { $0.deletedAt == nil })
        )
        #expect(
            Set(activeMessages.map(\.id)) == [
                exchangeA2.questionMessageID,
                exchangeA2.answerMessageID,
                exchangeB.questionMessageID,
                exchangeB.answerMessageID,
            ]
        )

        // Deleting unthreaded legacy messages (threadID: nil) leaves threaded chats intact.
        let unthreadedB = "01950000-0000-7000-8000-000000000969"
        readContext.insert(
            LocalAskNoteMessage(
                id: unthreadedB,
                userBookID: bookB,
                threadID: nil,
                role: .user,
                text: "Unthreaded on B",
                createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        try readContext.save()
        try await engine.deleteAskBookNotesThreadLocally(userBookID: bookB, threadID: nil)

        let postLegacyDeleteMessages = try ModelContext(container).fetch(
            FetchDescriptor<LocalAskNoteMessage>(predicate: #Predicate { $0.deletedAt == nil })
        )
        #expect(postLegacyDeleteMessages.contains(where: { $0.id == unthreadedB }) == false)
        #expect(postLegacyDeleteMessages.contains(where: { $0.id == exchangeB.questionMessageID }))
    }

    @Test("Treats unowned Ask My Notes threads and messages as existing library content")
    func prepareLocalStoreDetectsUnownedAskNoteThreadsAndMessages() async throws {
        let bookA = "01950000-0000-7000-8000-000000000991"

        let unownedThreadContainer = try ModelContainerFactory.makeInMemoryContainer()
        let unownedThreadContext = ModelContext(unownedThreadContainer)
        unownedThreadContext.insert(
            LocalAskNoteThread(
                id: "01950000-0000-7000-8000-000000000998",
                userBookID: bookA,
                title: "Unowned chat",
                createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        try unownedThreadContext.save()
        let unownedThreadEngine = SyncEngine(modelContainer: unownedThreadContainer)
        await #expect(throws: AuthError.invalidRequest("The app cannot verify who owns the saved library.")) {
            try await unownedThreadEngine.prepareLocalStore(for: Self.userID, allowLegacyOwnership: false)
        }

        let unownedMessageContainer = try ModelContainerFactory.makeInMemoryContainer()
        let unownedMessageContext = ModelContext(unownedMessageContainer)
        unownedMessageContext.insert(
            LocalAskNoteMessage(
                id: "01950000-0000-7000-8000-000000000999",
                userBookID: bookA,
                role: .user,
                text: "Unowned question",
                createdAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        try unownedMessageContext.save()
        let unownedMessageEngine = SyncEngine(modelContainer: unownedMessageContainer)
        await #expect(throws: AuthError.invalidRequest("The app cannot verify who owns the saved library.")) {
            try await unownedMessageEngine.prepareLocalStore(for: Self.userID, allowLegacyOwnership: false)
        }
    }

    @Test(
        "deleteNoteLocally prunes single-source themes and enqueues reflection upsert while keeping multi-source, unpulled, and empty-source themes"
    )
    func deleteNoteLocallyPrunesThemesAndEnqueuesUpsert() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let currentNow = Mutex(Self.fixedNow)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { currentNow.withLock { $0 } }
        )

        let bookID = "01950000-0000-7000-8000-000000001001"
        let noteDeleteID = "01950000-0000-7000-8000-000000001002"
        let noteKeepID = "01950000-0000-7000-8000-000000001003"
        let noteUnpulledID = "01950000-0000-7000-8000-000000001004"
        let noteUnrelatedID = "01950000-0000-7000-8000-000000001005"
        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "The Culture Code", author: "Daniel Coyle"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: noteDeleteID, userBookID: bookID, content: "Note to delete.", createdAt: Self.fixedNow)
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: noteKeepID, userBookID: bookID, content: "Note to keep.", createdAt: Self.fixedNow)
        )
        let fingerprints = [
            noteDeleteID: ReflectionThemeDiff.noteFingerprint(for: "Note to delete."),
            noteKeepID: ReflectionThemeDiff.noteFingerprint(for: "Note to keep."),
        ]
        let reflectionID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "Summary",
                whereStuck: "Stuck",
                ahaMoments: "Aha",
                personalConnections: "Conn",
                suggestedActions: [],
                summaryShort: "Short",
                themes: [
                    ReflectionTheme(
                        id: "theme-drop",
                        title: "Drop me",
                        headline: "Single source.",
                        sourceNoteIDs: [noteDeleteID]
                    ),
                    ReflectionTheme(
                        id: "theme-keep",
                        title: "Keep me",
                        headline: "Two sources.",
                        sourceNoteIDs: [noteDeleteID, noteKeepID]
                    ),
                    ReflectionTheme(
                        id: "theme-unpulled",
                        title: "Unpulled",
                        headline: "Source not local.",
                        sourceNoteIDs: [noteUnpulledID]
                    ),
                    ReflectionTheme(
                        id: "theme-empty",
                        title: "Empty",
                        headline: "No sources.",
                        sourceNoteIDs: []
                    ),
                ]
            ),
            sourceNoteFingerprints: fingerprints,
            usesStructuredThemes: true
        )
        let legacyReflectionID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "Legacy",
                whereStuck: "",
                ahaMoments: "",
                personalConnections: "",
                suggestedActions: [],
                summaryShort: "Legacy short",
                themes: [
                    ReflectionTheme(
                        id: "legacy-theme",
                        title: "Ignored",
                        headline: "Ignored.",
                        sourceNoteIDs: [noteDeleteID]
                    )
                ]
            ),
            usesStructuredThemes: false
        )

        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: noteUnrelatedID, userBookID: bookID, content: "Unrelated note.", createdAt: Self.fixedNow)
        )

        let deleteCtx = ModelContext(container)
        try deleteCtx.delete(model: LocalOutboxEntry.self)
        try deleteCtx.save()

        let unrelatedTime = Self.fixedNow.addingTimeInterval(30)
        currentNow.withLock { $0 = unrelatedTime }
        try await engine.deleteNoteLocally(noteID: noteUnrelatedID)

        let readAfterUnrelated = ModelContext(container)
        let unchangedRef = try #require(
            try readAfterUnrelated.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == reflectionID })
        )
        #expect(unchangedRef.stale == false)
        #expect(unchangedRef.themes.count == 4)
        #expect(
            try readAfterUnrelated.fetch(FetchDescriptor<LocalOutboxEntry>())
                .filter { $0.entityTypeRaw == OutboxEntityType.reflection.rawValue }.isEmpty
        )

        let deleteTime = Self.fixedNow.addingTimeInterval(60)
        currentNow.withLock { $0 = deleteTime }
        try await engine.deleteNoteLocally(noteID: noteDeleteID)

        let readContext = ModelContext(container)
        let reflection = try #require(
            try readContext.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == reflectionID })
        )
        #expect(reflection.themes.map(\.id) == ["theme-keep", "theme-unpulled", "theme-empty"])
        #expect(reflection.stale == true)
        #expect(reflection.updatedAt == deleteTime)

        let legacyReflection = try #require(
            try readContext.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == legacyReflectionID })
        )
        #expect(legacyReflection.stale == false)
        #expect(legacyReflection.themes.map(\.id) == ["legacy-theme"])

        let outbox = try readContext.fetch(FetchDescriptor<LocalOutboxEntry>())
        #expect(
            outbox.contains {
                $0.entityTypeRaw == OutboxEntityType.reflection.rawValue && $0.entityID == reflectionID
            }
        )
        #expect(
            outbox.contains {
                $0.entityTypeRaw == OutboxEntityType.reflection.rawValue && $0.entityID == legacyReflectionID
            } == false
        )

        _ = try await engine.syncNow(ignoreBackoff: true)
        let pushedReflection = try #require(
            await apiClient.pushedBatches.flatMap { $0 }.first(where: { $0.recordID == reflectionID })
        )
        let decrypted = try EncryptedRecordEnvelope.decrypt(
            pushedReflection.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: reflectionID,
            version: pushedReflection.version
        )
        if case let .reflection(payload) = decrypted.payload {
            #expect(payload.usesStructuredThemes == true)
            #expect(payload.themes?.map(\.id) == ["theme-keep", "theme-unpulled", "theme-empty"])
            #expect(payload.sourceNoteFingerprints == fingerprints)
            #expect(payload.stale == true)
        } else {
            Issue.record("Expected decrypted reflection payload")
        }

        // Deleting one source of a multi-source theme while another source stays active marks stale without upsert.
        let secondBookID = "01950000-0000-7000-8000-000000001006"
        let multiNoteA = "01950000-0000-7000-8000-000000001007"
        let multiNoteB = "01950000-0000-7000-8000-000000001008"
        try await engine.addBookLocally(AddBookMutation(id: secondBookID, title: "Multi", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: multiNoteA, userBookID: secondBookID, content: "A", createdAt: deleteTime)
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: multiNoteB, userBookID: secondBookID, content: "B", createdAt: deleteTime)
        )
        let multiRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: secondBookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [
                    ReflectionTheme(
                        id: "t-multi", title: "M", headline: "H", sourceNoteIDs: [multiNoteA, multiNoteB]
                    )
                ]
            ),
            usesStructuredThemes: true
        )
        let clearMultiOutbox = ModelContext(container)
        try clearMultiOutbox.delete(model: LocalOutboxEntry.self)
        try clearMultiOutbox.save()

        currentNow.withLock { $0 = deleteTime.addingTimeInterval(30) }
        try await engine.deleteNoteLocally(noteID: multiNoteA)
        let multiCheckCtx = ModelContext(container)
        let multiRef = try #require(
            try multiCheckCtx.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == multiRefID })
        )
        #expect(multiRef.stale == true)
        #expect(multiRef.updatedAt == deleteTime)
        #expect(multiRef.themes.map(\.id) == ["t-multi"])
        #expect(
            try multiCheckCtx.fetch(FetchDescriptor<LocalOutboxEntry>())
                .filter { $0.entityTypeRaw == OutboxEntityType.reflection.rawValue && $0.entityID == multiRefID }
                .isEmpty
        )

        // Deleting a note present only in sourceNoteFingerprints marks stale without changing themes or upserting.
        let fpBookID = "01950000-0000-7000-8000-000000001050"
        let fpDeletedNote = "01950000-0000-7000-8000-000000001051"
        let fpLiveNote = "01950000-0000-7000-8000-000000001052"
        let fpSeedTime = deleteTime.addingTimeInterval(60)
        currentNow.withLock { $0 = fpSeedTime }
        try await engine.addBookLocally(AddBookMutation(id: fpBookID, title: "FP", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: fpDeletedNote, userBookID: fpBookID, content: "Gone", createdAt: fpSeedTime)
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: fpLiveNote, userBookID: fpBookID, content: "Stay", createdAt: fpSeedTime)
        )
        let fpRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: fpBookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-live-only", title: "L", headline: "H", sourceNoteIDs: [fpLiveNote])]
            ),
            sourceNoteFingerprints: [
                fpDeletedNote: ReflectionThemeDiff.noteFingerprint(for: "Gone"),
                fpLiveNote: ReflectionThemeDiff.noteFingerprint(for: "Stay"),
            ],
            usesStructuredThemes: true
        )
        let clearFPOutbox = ModelContext(container)
        try clearFPOutbox.delete(model: LocalOutboxEntry.self)
        try clearFPOutbox.save()

        currentNow.withLock { $0 = fpSeedTime.addingTimeInterval(30) }
        try await engine.deleteNoteLocally(noteID: fpDeletedNote)
        let fpCheckCtx = ModelContext(container)
        let fpRef = try #require(
            try fpCheckCtx.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == fpRefID })
        )
        #expect(fpRef.stale == true)
        #expect(fpRef.themes.map(\.id) == ["t-live-only"])
        #expect(fpRef.updatedAt == fpSeedTime)
        #expect(
            try fpCheckCtx.fetch(FetchDescriptor<LocalOutboxEntry>())
                .filter { $0.entityTypeRaw == OutboxEntityType.reflection.rawValue && $0.entityID == fpRefID }
                .isEmpty
        )
    }

    @Test("Reflect answer lifecycle syncs upserts, deletes, book cascade, and unowned guard")
    func reflectAnswerLifecycleAndGuards() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let currentNow = Mutex(Self.fixedNow)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { currentNow.withLock { $0 } }
        )

        let bookID = "01950000-0000-7000-8000-000000001010"
        let answerDeleteID = "01950000-0000-7000-8000-000000001011"
        let answerCascadeID = "01950000-0000-7000-8000-000000001012"
        let answeredTime = Self.fixedNow.addingTimeInterval(10)
        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"))
        currentNow.withLock { $0 = answeredTime }
        try await engine.saveReflectAnswerLocally(
            SaveReflectAnswerMutation(
                id: answerDeleteID,
                userBookID: bookID,
                question: "Q1?",
                answer: "A1",
                relatedNoteIDs: ["n1"],
                answeredAt: answeredTime
            )
        )
        try await engine.saveReflectAnswerLocally(
            SaveReflectAnswerMutation(
                id: answerCascadeID,
                userBookID: bookID,
                question: "Q2?",
                answer: "A2",
                answeredAt: answeredTime
            )
        )
        _ = try await engine.syncNow(ignoreBackoff: true)

        let upsertItems = await apiClient.pushedBatches.flatMap { $0 }.filter { $0.deleted == false }
        let pushedAnswer = try #require(upsertItems.first(where: { $0.recordID == answerDeleteID }))
        let decryptedUpsert = try EncryptedRecordEnvelope.decrypt(
            pushedAnswer.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: answerDeleteID,
            version: pushedAnswer.version
        )
        #expect(decryptedUpsert.entityType == .reflectAnswer)
        if case let .reflectAnswer(payload) = decryptedUpsert.payload {
            #expect(payload.id == answerDeleteID)
            #expect(payload.userBookID == bookID)
            #expect(payload.question == "Q1?")
            #expect(payload.answer == "A1")
            #expect(payload.relatedNoteIDs == ["n1"])
            #expect(payload.answeredAt == answeredTime)
        } else {
            Issue.record("Expected decrypted reflectAnswer upsert payload")
        }

        let deleteTime = Self.fixedNow.addingTimeInterval(60)
        currentNow.withLock { $0 = deleteTime }
        try await engine.deleteReflectAnswerLocally(answerID: answerDeleteID)
        try await engine.deleteBookLocally(bookID: bookID)
        _ = try await engine.syncNow(ignoreBackoff: true)

        let pushed = await apiClient.pushedBatches.flatMap { $0 }
        let deletedItems = pushed.filter(\.deleted)

        for targetID in [answerDeleteID, answerCascadeID] {
            let deletedAnswerItem = try #require(deletedItems.first(where: { $0.recordID == targetID }))
            let decryptedTombstone = try EncryptedRecordEnvelope.decrypt(
                deletedAnswerItem.ciphertext,
                masterKey: Self.masterKey,
                userID: Self.userID,
                recordID: targetID,
                version: deletedAnswerItem.version
            )
            #expect(decryptedTombstone.entityType == .reflectAnswer)
            #expect(decryptedTombstone.deletedAt == deleteTime)
        }

        let readContext = ModelContext(container)
        let storedAnswers = try readContext.fetch(FetchDescriptor<LocalReflectAnswer>())
        #expect(storedAnswers.first(where: { $0.id == answerDeleteID })?.deletedAt == deleteTime)
        #expect(storedAnswers.first(where: { $0.id == answerCascadeID })?.deletedAt == deleteTime)

        let unownedContainer = try ModelContainerFactory.makeInMemoryContainer()
        let unownedContext = ModelContext(unownedContainer)
        unownedContext.insert(
            LocalReflectAnswer(
                id: "01950000-0000-7000-8000-000000001013",
                userBookID: bookID,
                question: "Unowned Q?",
                answer: "Unowned A",
                answeredAt: Self.fixedNow,
                updatedAt: Self.fixedNow
            )
        )
        try unownedContext.save()
        let unownedEngine = SyncEngine(modelContainer: unownedContainer)
        await #expect(throws: AuthError.invalidRequest("The app cannot verify who owns the saved library.")) {
            try await unownedEngine.prepareLocalStore(for: Self.userID, allowLegacyOwnership: false)
        }
    }

    @Test("Action confirmationState transitions on create and update")
    func actionConfirmationStateTransitions() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000001020"
        let customID = "01950000-0000-7000-8000-000000001021"
        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Test", author: "Author"))
        try await engine.createBookActionLocally(
            CreateBookActionMutation(id: customID, userBookID: bookID, text: "Custom action", sortOrder: 0)
        )
        let seedCtx = ModelContext(container)
        let seededTexts = ["Sort only", "Edit text", "Mark done", "Mark user edited", "Explicit confirm"]
        for (offset, text) in seededTexts.enumerated() {
            seedCtx.insert(
                LocalReflectionAction(
                    id: "01950000-0000-7000-8000-00000000103\(offset)",
                    userBookID: bookID,
                    text: text,
                    isCompleted: false,
                    isUserEdited: false,
                    confirmationState: .needsReview,
                    sortOrder: offset + 1,
                    updatedAt: Self.fixedNow
                )
            )
        }
        try seedCtx.save()

        let readCtx = ModelContext(container)
        let actions = try readCtx.fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(actions.first(where: { $0.id == customID })?.confirmationStateRaw == "confirmed")

        let sortOnly = try #require(actions.first(where: { $0.text == "Sort only" }))
        let editText = try #require(actions.first(where: { $0.text == "Edit text" }))
        let markDone = try #require(actions.first(where: { $0.text == "Mark done" }))
        let markEdited = try #require(actions.first(where: { $0.text == "Mark user edited" }))
        let explicitConfirm = try #require(actions.first(where: { $0.text == "Explicit confirm" }))

        let clearOutboxCtx = ModelContext(container)
        for entry in try clearOutboxCtx.fetch(FetchDescriptor<LocalOutboxEntry>()) {
            clearOutboxCtx.delete(entry)
        }
        try clearOutboxCtx.save()

        try await engine.updateActionLocally(
            UpdateActionMutation(id: sortOnly.id, isCompleted: false, sortOrder: 9)
        )
        try await engine.updateActionLocally(UpdateActionMutation(id: editText.id, text: "Edited text"))
        try await engine.updateActionLocally(UpdateActionMutation(id: markDone.id, isCompleted: true))
        try await engine.updateActionLocally(UpdateActionMutation(id: markEdited.id, isUserEdited: true))
        try await engine.updateActionLocally(
            UpdateActionMutation(id: explicitConfirm.id, confirmationState: .confirmed)
        )

        let checkCtx = ModelContext(container)
        let updated = try checkCtx.fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(updated.first(where: { $0.id == sortOnly.id })?.confirmationStateRaw == "needs_review")
        #expect(updated.first(where: { $0.id == editText.id })?.confirmationStateRaw == "confirmed")
        #expect(updated.first(where: { $0.id == markDone.id })?.confirmationStateRaw == "confirmed")
        #expect(updated.first(where: { $0.id == markEdited.id })?.confirmationStateRaw == "confirmed")
        #expect(updated.first(where: { $0.id == explicitConfirm.id })?.confirmationStateRaw == "confirmed")

        try await engine.updateActionLocally(UpdateActionMutation(id: markDone.id, isCompleted: false))
        let reopenCtx = ModelContext(container)
        let reopened = try #require(
            try reopenCtx.fetch(FetchDescriptor<LocalReflectionAction>()).first(where: { $0.id == markDone.id })
        )
        #expect(reopened.isCompleted == false)
        #expect(reopened.confirmationStateRaw == "confirmed")

        let actionOutboxIDs = Set(
            try checkCtx.fetch(FetchDescriptor<LocalOutboxEntry>())
                .filter { $0.entityTypeRaw == OutboxEntityType.action.rawValue }
                .map(\.entityID)
        )
        let expectedIDs: Set<String> = [sortOnly.id, editText.id, markDone.id, markEdited.id, explicitConfirm.id]
        #expect(actionOutboxIDs == expectedIDs)
    }

    @Test("saveGeneratedReflectionLocally re-checks concurrent note deletes, edits, additions, and cleared text")
    func saveGeneratedReflectionRechecksCurrentNotes() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let currentNow = Mutex(Self.fixedNow)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { currentNow.withLock { $0 } }
        )

        let bookID = "01950000-0000-7000-8000-000000001030"
        let noteA = "01950000-0000-7000-8000-000000001031"
        let noteB = "01950000-0000-7000-8000-000000001032"
        let noteC = "01950000-0000-7000-8000-000000001033"
        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Race", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteA, userBookID: bookID, content: "Note A", createdAt: Self.fixedNow)
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteB, userBookID: bookID, content: "Note B", createdAt: Self.fixedNow)
        )
        let preFingerprints = [
            noteA: ReflectionThemeDiff.noteFingerprint(for: "Note A"),
            noteB: ReflectionThemeDiff.noteFingerprint(for: "Note B"),
        ]

        // Delete A during generation.
        try await engine.deleteNoteLocally(noteID: noteA)
        let deletedRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [
                    ReflectionTheme(id: "t-a", title: "A", headline: "H", sourceNoteIDs: [noteA]),
                    ReflectionTheme(id: "t-b", title: "B", headline: "H", sourceNoteIDs: [noteB]),
                ]
            ),
            sourceNoteFingerprints: preFingerprints,
            usesStructuredThemes: true
        )

        // Edit B during generation (without deleting).
        let book2ID = "01950000-0000-7000-8000-000000001034"
        try await engine.addBookLocally(AddBookMutation(id: book2ID, title: "Race 2", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteC, userBookID: book2ID, content: "Original C", createdAt: Self.fixedNow)
        )
        let preC = [noteC: ReflectionThemeDiff.noteFingerprint(for: "Original C")]
        try await engine.updateNoteLocally(noteID: noteC, content: "Edited C")
        let editedRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: book2ID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-c", title: "C", headline: "H", sourceNoteIDs: [noteC])]
            ),
            sourceNoteFingerprints: preC,
            usesStructuredThemes: true
        )

        // Add a note and clear another note to whitespace during generation.
        let book3ID = "01950000-0000-7000-8000-000000001035"
        let noteD = "01950000-0000-7000-8000-000000001036"
        let noteE = "01950000-0000-7000-8000-000000001037"
        try await engine.addBookLocally(AddBookMutation(id: book3ID, title: "Race 3", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteD, userBookID: book3ID, content: "Note D", createdAt: Self.fixedNow)
        )
        let preD = [noteD: ReflectionThemeDiff.noteFingerprint(for: "Note D")]
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteE, userBookID: book3ID, content: "Note E", createdAt: Self.fixedNow)
        )
        let addedRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: book3ID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-d", title: "D", headline: "H", sourceNoteIDs: [noteD])]
            ),
            sourceNoteFingerprints: preD,
            usesStructuredThemes: true
        )

        let book4ID = "01950000-0000-7000-8000-000000001038"
        let noteF = "01950000-0000-7000-8000-000000001039"
        try await engine.addBookLocally(AddBookMutation(id: book4ID, title: "Race 4", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteF, userBookID: book4ID, content: "Note F", createdAt: Self.fixedNow)
        )
        let preF = [noteF: ReflectionThemeDiff.noteFingerprint(for: "Note F")]
        try await engine.updateNoteLocally(noteID: noteF, content: "   \n ")
        let clearedRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: book4ID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-f", title: "F", headline: "H", sourceNoteIDs: [noteF])]
            ),
            sourceNoteFingerprints: preF,
            usesStructuredThemes: true
        )

        // Clean path: unchanged notes keep stale == false.
        let book5ID = "01950000-0000-7000-8000-000000001040"
        let noteG = "01950000-0000-7000-8000-000000001041"
        try await engine.addBookLocally(AddBookMutation(id: book5ID, title: "Clean", author: "Author"))
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteG, userBookID: book5ID, content: "Note G", createdAt: Self.fixedNow)
        )
        let preG = [noteG: ReflectionThemeDiff.noteFingerprint(for: "Note G")]
        let cleanRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: book5ID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-g", title: "G", headline: "H", sourceNoteIDs: [noteG])]
            ),
            sourceNoteFingerprints: preG,
            usesStructuredThemes: true
        )

        // Empty sourceNoteFingerprints: tombstoned theme drops with stale true; live-only stays stale false.
        let emptyFpTombRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-empty-tomb", title: "T", headline: "H", sourceNoteIDs: [noteA])]
            ),
            sourceNoteFingerprints: [:],
            usesStructuredThemes: true
        )
        let emptyFpLiveRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-empty-live", title: "L", headline: "H", sourceNoteIDs: [noteB])]
            ),
            sourceNoteFingerprints: [:],
            usesStructuredThemes: true
        )
        // Isolated hasDeletedSource: deleted note exists only in sourceNoteFingerprints, not in result.themes.
        let fpOnlyDeletedRefID = try await engine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "", suggestedActions: [],
                summaryShort: "",
                themes: [ReflectionTheme(id: "t-b-only", title: "B", headline: "H", sourceNoteIDs: [noteB])]
            ),
            sourceNoteFingerprints: preFingerprints,
            usesStructuredThemes: true
        )

        let readCtx = ModelContext(container)
        let reflections = try readCtx.fetch(FetchDescriptor<LocalReflection>())
        let deletedRef = try #require(reflections.first(where: { $0.id == deletedRefID }))
        #expect(deletedRef.themes.map(\.id) == ["t-b"])
        #expect(deletedRef.stale == true)
        let editedRef = try #require(reflections.first(where: { $0.id == editedRefID }))
        #expect(editedRef.themes.map(\.id) == ["t-c"])
        #expect(editedRef.stale == true)
        #expect(reflections.first(where: { $0.id == addedRefID })?.stale == true)
        #expect(reflections.first(where: { $0.id == clearedRefID })?.stale == true)
        let cleanRef = try #require(reflections.first(where: { $0.id == cleanRefID }))
        #expect(cleanRef.themes.map(\.id) == ["t-g"])
        #expect(cleanRef.stale == false)
        let emptyFpTombRef = try #require(reflections.first(where: { $0.id == emptyFpTombRefID }))
        #expect(emptyFpTombRef.themes.isEmpty)
        #expect(emptyFpTombRef.stale == true)
        let emptyFpLiveRef = try #require(reflections.first(where: { $0.id == emptyFpLiveRefID }))
        #expect(emptyFpLiveRef.themes.map(\.id) == ["t-empty-live"])
        #expect(emptyFpLiveRef.stale == false)
        let fpOnlyDeletedRef = try #require(reflections.first(where: { $0.id == fpOnlyDeletedRefID }))
        #expect(fpOnlyDeletedRef.themes.map(\.id) == ["t-b-only"])
        #expect(fpOnlyDeletedRef.stale == true)
    }

    @Test("PushRecords conflict with server note tombstone soft-deletes note and prunes themes locally only")
    func pushConflictNoteTombstonePrunesThemesLocally() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000001301"
        let noteID = "01950000-0000-7000-8000-000000001302"
        let reflectionID = "01950000-0000-7000-8000-000000001303"
        let seedTime = Self.fixedNow
        let conflictTime = Self.fixedNow.addingTimeInterval(60)

        let seedCtx = ModelContext(container)
        seedCtx.insert(LocalBook(id: bookID, title: "Conflict", author: "Author", notesCount: 1))
        seedCtx.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: "Local note before conflict",
                transcriptionStatus: .ready,
                createdAt: seedTime,
                updatedAt: seedTime,
                syncSeq: 10,
                recordVersion: 1
            )
        )
        seedCtx.insert(
            LocalReflection(
                id: reflectionID,
                userBookID: bookID,
                version: 1,
                status: .ready,
                usesStructuredThemes: true,
                themes: [
                    ReflectionTheme(id: "t-drop", title: "Drop", headline: "H", sourceNoteIDs: [noteID])
                ],
                sourceNoteFingerprints: [
                    noteID: ReflectionThemeDiff.noteFingerprint(for: "Local note before conflict")
                ],
                generatedAt: seedTime,
                stale: false,
                updatedAt: seedTime,
                syncSeq: 11,
                recordVersion: 1
            )
        )
        try seedCtx.save()

        let tombstoneEnvelope = EncryptedRecordEnvelope.tombstone(entityType: .note, deletedAt: conflictTime)
        let tombstoneCiphertext = try tombstoneEnvelope.encrypt(
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: noteID,
            version: 2
        )
        let serverTombstone = EncryptedRecordDTO(
            recordID: noteID,
            version: 2,
            ciphertext: tombstoneCiphertext,
            updatedAt: conflictTime,
            deletedAt: conflictTime,
            syncSeq: 20
        )

        let apiClient = FakeAPIClient(
            pushRecordsHandler: { _ in
                PushRecordsResultDTO(
                    nextCursor: 20,
                    committed: [],
                    conflicts: [RecordConflictDTO(recordID: noteID, serverRecord: serverTombstone)],
                    serverTime: conflictTime
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { conflictTime }
        )

        try await engine.updateNoteLocally(noteID: noteID, content: "Edited locally after remote delete")
        _ = try await engine.syncNow(ignoreBackoff: true)

        let readCtx = ModelContext(container)
        let note = try #require(
            try readCtx.fetch(FetchDescriptor<LocalNote>()).first(where: { $0.id == noteID })
        )
        #expect(note.deletedAt == conflictTime)

        let reflection = try #require(
            try readCtx.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == reflectionID })
        )
        #expect(reflection.themes.isEmpty)
        #expect(reflection.stale == true)
        #expect(reflection.updatedAt == seedTime)

        let outbox = try readCtx.fetch(FetchDescriptor<LocalOutboxEntry>())
        #expect(outbox.filter { $0.entityTypeRaw == OutboxEntityType.reflection.rawValue }.isEmpty)
    }
}
