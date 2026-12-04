import Foundation
import ReflectionReadCore
import SwiftData
import Testing

struct OutboxSyncTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func offlineMutationsPersistAcrossEngineRelaunchAndFlushInFIFOOrder() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient()

        let firstEngine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000101"
        let noteID = "01950000-0000-7000-8000-000000000102"
        let actionID = "01950000-0000-7000-8000-000000000103"

        try await firstEngine.addBookLocally(
            AddBookMutation(id: bookID, title: "Give and Take", author: "Adam Grant", pageCount: 320, currentPage: 50, status: .reading, skills: ["Leadership"])
        )
        try await firstEngine.updateBookLocally(
            UpdateBookMutation(id: bookID, currentPage: 108)
        )
        try await firstEngine.createTextNoteLocally(
            CreateTextNoteMutation(id: noteID, userBookID: bookID, content: "Strategic giving creates long-term value.", createdAt: Self.fixedNow)
        )
        try await firstEngine.createBookActionLocally(
            CreateBookActionMutation(id: actionID, userBookID: bookID, text: "Try give-first in next 1:1", sortOrder: 0)
        )

        #expect(try await firstEngine.pendingOutboxCount() == 4)

        // Simulate full app relaunch with a brand new SyncEngine backed by the same SwiftData container.
        let relaunchedEngine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )
        let report = try await relaunchedEngine.syncNow(ignoreBackoff: true)

        #expect(report.flushedCount == 4)
        #expect(report.pendingOutboxCount == 0)

        let callOrder = await apiClient.calls.map(\.procedure)
        #expect(callOrder == ["AddBook", "UpdateBook", "CreateTextNote", "CreateBookAction", "PullDelta"])

        for call in await apiClient.calls.prefix(4) {
            let key = try #require(call.idempotencyKey)
            #expect(key.count >= 8)
            #expect(key.count <= 128)
        }
    }

    @Test
    func transientFailureRetainsExactIdempotencyKeyAcrossRetry() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000201"
        let apiClient = FakeAPIClient(addBookHandler: { _, _ throws(APIError) in
            throw .unavailable("offline")
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"))

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 0)
        #expect(firstReport.pendingOutboxCount == 1)

        await apiClient.setAddBookHandler { mutation, _ in
            UserBookDTO(id: mutation.id, title: mutation.title, author: mutation.author, updatedAt: Self.fixedNow, syncSeq: 12)
        }

        let retryReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(retryReport.flushedCount == 1)
        #expect(retryReport.pendingOutboxCount == 0)

        let addCalls = await apiClient.calls.filter { $0.procedure == "AddBook" }
        #expect(addCalls.count == 2)
        #expect(addCalls[0].idempotencyKey == addCalls[1].idempotencyKey)
    }

    @Test
    func parentBookTransientErrorBlocksDependentChildNoteUntilBookSyncs() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000251"
        let noteID = "01950000-0000-7000-8000-000000000252"

        let apiClient = FakeAPIClient(
            addBookHandler: { _, _ throws(APIError) in
                throw .unavailable("transient book failure")
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"))
        try await engine.createTextNoteLocally(CreateTextNoteMutation(id: noteID, userBookID: bookID, content: "Focus blocks", createdAt: Self.fixedNow))

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 0)
        #expect(firstReport.pendingOutboxCount == 2)
        #expect(await apiClient.calls.contains(where: { $0.procedure == "CreateTextNote" }) == false)

        await apiClient.setAddBookHandler { mutation, _ in
            UserBookDTO(id: mutation.id, title: mutation.title, author: mutation.author, updatedAt: Self.fixedNow, syncSeq: 15)
        }

        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 2)
        #expect(secondReport.pendingOutboxCount == 0)
    }

    @Test
    func voiceUploadResumesFromSignedUploadAndHandlesConsentRequiredWithoutBlockingOtherItems() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000301"
        let voiceNoteID = "01950000-0000-7000-8000-000000000302"
        let textNoteID = "01950000-0000-7000-8000-000000000303"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "voice-\(UUID().uuidString).m4a")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let apiClient = FakeAPIClient(enqueueTranscriptionHandler: { _, _ throws(APIError) in
            throw .consentRequired
        })
        let mediaClient = FakeMediaTransferClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 42,
                audioSizeBytes: 4,
                waveformPeaks: [0.2, 0.8, 0.5],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000399"
            )
        )
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(id: textNoteID, userBookID: bookID, content: "Still syncs without AI consent", createdAt: Self.fixedNow)
        )

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 1)
        #expect(await mediaClient.uploadedObjectKeys == ["users/u1/audio/\(voiceNoteID).m4a"])

        await apiClient.setEnqueueTranscriptionHandler { noteID, _ in
            NoteDTO(id: noteID, userBookID: bookID, kind: .voice, transcriptionStatus: .processing, updatedAt: Self.fixedNow, syncSeq: 55)
        }
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 1)
        #expect(secondReport.pendingOutboxCount == 0)
        #expect(await mediaClient.uploadedObjectKeys.count == 1)

        let enqueueCalls = await apiClient.calls.filter { $0.procedure == "EnqueueNoteTranscription" }
        #expect(enqueueCalls.count == 2)
        #expect(enqueueCalls[0].idempotencyKey == "01950000-0000-7000-8000-000000000399")
        #expect(enqueueCalls[1].idempotencyKey == "01950000-0000-7000-8000-000000000399")
    }

    @Test
    func expiredSignedUpload403ClearsCachedURLAndRetriesCleanly() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000351"
        let voiceNoteID = "01950000-0000-7000-8000-000000000352"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "voice-403-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient(uploadHandler: { _, _ throws(APIError) in
            throw .mediaTransferFailed(403)
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 15,
                audioSizeBytes: 2,
                waveformPeaks: [0.4],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000398"
            )
        )

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 0)
        #expect(firstReport.pendingOutboxCount == 1)

        await mediaClient.setUploadHandler { _, _ in }
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 1)
        #expect(secondReport.pendingOutboxCount == 0)
        #expect(await apiClient.calls.filter { $0.procedure == "InitVoiceNote" }.count == 2)
    }

    @Test
    func deletingUnsyncedBookOfflinePrunesChildOutboxEntriesWithoutCallingServer() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000381"
        let noteID = "01950000-0000-7000-8000-000000000382"
        let tempCoverURL = FileManager.default.temporaryDirectory.appending(path: "delete-book-cover-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8]).write(to: tempCoverURL)
        defer { try? FileManager.default.removeItem(at: tempCoverURL) }
        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Draft Book", author: "Author"),
            customCoverLocalPath: tempCoverURL.path
        )
        try await engine.createTextNoteLocally(CreateTextNoteMutation(id: noteID, userBookID: bookID, content: "Draft note", createdAt: Self.fixedNow))
        try await engine.deleteBookLocally(bookID: bookID)

        #expect(try await engine.pendingOutboxCount() == 0)
        #expect(FileManager.default.fileExists(atPath: tempCoverURL.path) == false)

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 0)
        #expect(report.pendingOutboxCount == 0)
        #expect(await apiClient.calls.map(\.procedure) == ["PullDelta"])
    }

    @Test
    func inFlightOutboxResponseWithAheadServerClockDoesNotOverwriteNewerLocalEdit() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000385"
        let deviceNow = Self.fixedNow
        let serverAheadNow = Self.fixedNow.addingTimeInterval(60)
        let gate = AsyncGate()

        let apiClient = FakeAPIClient(
            pullDeltaHandler: { _, _ in
                DeltaPageDTO(
                    nextCursor: 20,
                    hasMore: false,
                    serverTime: serverAheadNow,
                    books: [
                        UserBookDTO(id: bookID, title: "Deep Work", author: "Cal Newport", currentPage: 10, status: .reading, updatedAt: serverAheadNow, syncSeq: 20),
                    ]
                )
            },
            addBookHandler: { mutation, _ in
                await gate.signalStartedAndWaitToResume()
                return UserBookDTO(
                    id: mutation.id,
                    title: mutation.title,
                    author: mutation.author,
                    currentPage: mutation.currentPage,
                    status: mutation.status,
                    updatedAt: serverAheadNow,
                    syncSeq: 20
                )
            },
            updateBookHandler: { mutation, _ in
                UserBookDTO(
                    id: mutation.id,
                    title: "Deep Work",
                    author: "Cal Newport",
                    currentPage: mutation.currentPage ?? 0,
                    status: .reading,
                    updatedAt: serverAheadNow.addingTimeInterval(5),
                    syncSeq: 21
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { deviceNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport", currentPage: 10))

        let syncTask = Task {
            try await engine.syncNow(ignoreBackoff: true)
        }
        await gate.waitUntilStarted()

        // Queue a newer local edit while AddBook is in flight on a device whose clock lags server UTC.
        try await engine.updateBookLocally(UpdateBookMutation(id: bookID, currentPage: 150))
        await gate.resume()

        let report = try await syncTask.value
        #expect(report.pendingOutboxCount == 0)
        #expect(await apiClient.calls.map(\.procedure).contains("UpdateBook"))

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(book.currentPage == 150)
    }

    @Test
    func deletingBookWhileInitialAddBookIsInFlightEnqueuesAndSendsDeleteBook() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000386"
        let gate = AsyncGate()

        let apiClient = FakeAPIClient(
            addBookHandler: { mutation, _ in
                await gate.signalStartedAndWaitToResume()
                return UserBookDTO(
                    id: mutation.id,
                    title: mutation.title,
                    author: mutation.author,
                    status: mutation.status,
                    updatedAt: Self.fixedNow,
                    syncSeq: 30
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Transient Book", author: "Author"))

        let syncTask = Task {
            try await engine.syncNow(ignoreBackoff: true)
        }
        await gate.waitUntilStarted()

        try await engine.deleteBookLocally(bookID: bookID)
        await gate.resume()

        _ = try await syncTask.value
        _ = try await engine.syncNow(ignoreBackoff: true)

        let procedures = await apiClient.calls.map(\.procedure)
        #expect(procedures.contains("AddBook"))
        #expect(procedures.contains("DeleteBook"))

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(book.deletedAt != nil)
        #expect(try await engine.pendingOutboxCount() == 0)
    }

    @Test
    func persistentVoiceUpload403StopsRetryingAfterRefreshCap() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000387"
        let voiceNoteID = "01950000-0000-7000-8000-000000000388"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "voice-403-cap-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient(uploadHandler: { _, _ throws(APIError) in
            throw .mediaTransferFailed(403)
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 15,
                audioSizeBytes: 2,
                waveformPeaks: [0.4],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000389"
            )
        )

        _ = try await engine.syncNow(ignoreBackoff: true)
        _ = try await engine.syncNow(ignoreBackoff: true)
        let finalReport = try await engine.syncNow(ignoreBackoff: true)

        #expect(finalReport.pendingOutboxCount == 0)
        #expect(await apiClient.calls.filter { $0.procedure == "InitVoiceNote" }.count == 3)

        let readContext = ModelContext(container)
        let failedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(failedNote.transcriptionStatus == .failed)
        #expect(failedNote.transcriptionError != nil)
    }

    @Test
    func customBookCoverUploadRunsAfterAddBookAndUpdatesCoverKey() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000390"
        let tempCoverURL = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE0]).write(to: tempCoverURL)
        defer { try? FileManager.default.removeItem(at: tempCoverURL) }

        let apiClient = FakeAPIClient(
            updateBookHandler: { mutation, _ in
                #expect(mutation.customCoverGCSKey == .set("users/u1/covers/\(bookID).jpg"))
                #expect(mutation.updateMaskPaths == ["custom_cover_gcs_key"])
                return UserBookDTO(
                    id: mutation.id,
                    title: "Manual Book",
                    author: "Author",
                    coverURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/covers/\(bookID).jpg?signed=1"),
                    updatedAt: Self.fixedNow.addingTimeInterval(20),
                    syncSeq: 22
                )
            }
        )
        let mediaClient = FakeMediaTransferClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Manual Book", author: "Author"),
            customCoverLocalPath: tempCoverURL.path
        )
        try await engine.enqueueBookCoverUploadLocally(
            BookCoverUploadMutation(
                userBookID: bookID,
                localFilePath: tempCoverURL.path,
                contentType: "image/jpeg",
                sizeBytes: 4,
                updateBookIdempotencyKey: "01950000-0000-7000-8000-000000000391"
            )
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 2)
        #expect(report.pendingOutboxCount == 0)
        #expect(await apiClient.calls.map(\.procedure) == ["AddBook", "InitBookCoverUpload", "UpdateBook", "PullDelta"])
        #expect(await mediaClient.uploadedObjectKeys == ["users/u1/covers/\(bookID).jpg"])

        let readContext = ModelContext(container)
        let book = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(book.customCoverLocalPath == tempCoverURL.path)
        #expect(book.coverURLString == "https://storage.googleapis.com/reflection-read-user-media/users/u1/covers/\(bookID).jpg?signed=1")
    }

    @Test
    func customBookCoverUpload403RefreshesSignedURLAndCompletes() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000392"
        let tempCoverURL = FileManager.default.temporaryDirectory.appending(path: "cover-403-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: tempCoverURL)
        defer { try? FileManager.default.removeItem(at: tempCoverURL) }

        let apiClient = FakeAPIClient()
        let mediaClient = FakeMediaTransferClient(uploadHandler: { _, _ throws(APIError) in
            throw .mediaTransferFailed(403)
        })
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Cover Retry", author: "Author"))
        try await engine.enqueueBookCoverUploadLocally(
            BookCoverUploadMutation(
                userBookID: bookID,
                localFilePath: tempCoverURL.path,
                contentType: "image/jpeg",
                sizeBytes: 3,
                updateBookIdempotencyKey: "01950000-0000-7000-8000-000000000393"
            )
        )

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 1)
        #expect(firstReport.pendingOutboxCount == 1)

        await mediaClient.setUploadHandler { _, _ in }
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 1)
        #expect(secondReport.pendingOutboxCount == 0)

        let initCalls = await apiClient.calls.filter { $0.procedure == "InitBookCoverUpload" }
        #expect(initCalls.count == 2)
        #expect(initCalls[0].idempotencyKey != initCalls[1].idempotencyKey)
    }

    @Test
    func deletingVoiceNoteLocallyRemovesLocalAudioFileAndPrunesPendingUpload() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000394"
        let voiceNoteID = "01950000-0000-7000-8000-000000000395"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "delete-note-audio-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02, 0x03]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 12,
                audioSizeBytes: 3,
                waveformPeaks: [0.2, 0.8],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000396"
            )
        )
        try await engine.deleteNoteLocally(noteID: voiceNoteID)

        #expect(try await engine.pendingOutboxCount() == 0)
        #expect(FileManager.default.fileExists(atPath: tempAudioURL.path) == false)
    }

    @Test
    func retryVoiceTranscriptionEnqueuesAndFlushesEnqueueNoteTranscription() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000397"
        let voiceNoteID = "01950000-0000-7000-8000-000000000398"

        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalNote(
                id: voiceNoteID,
                userBookID: bookID,
                kind: .voice,
                content: "",
                waveformPeaks: [0.3, 0.7],
                audioDurationSec: 25,
                audioSizeBytes: 8000,
                transcriptionStatus: .failed,
                transcriptionError: "Temporary error",
                syncSeq: 50
            )
        )
        try seedContext.save()

        let apiClient = FakeAPIClient(
            enqueueTranscriptionHandler: { noteID, _ in
                NoteDTO(
                    id: noteID,
                    userBookID: bookID,
                    kind: .voice,
                    transcriptionStatus: .processing,
                    updatedAt: Self.fixedNow,
                    syncSeq: 55
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.retryVoiceTranscriptionLocally(noteID: voiceNoteID)
        let report = try await engine.syncNow(ignoreBackoff: true)

        #expect(report.flushedCount == 1)
        #expect(report.pendingOutboxCount == 0)
        #expect(await apiClient.calls.map(\.procedure) == ["EnqueueNoteTranscription", "PullDelta"])

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.transcriptionStatus == .processing)
        #expect(note.transcriptionError == nil)
    }

    @Test
    func setNoteLocalAudioPathCachesDownloadedAudioWithoutEnqueueingOutbox() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let voiceNoteID = "01950000-0000-7000-8000-000000000399"
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalNote(
                id: voiceNoteID,
                userBookID: "01950000-0000-7000-8000-000000000397",
                kind: .voice,
                transcriptionStatus: .ready,
                syncSeq: 60
            )
        )
        try seedContext.save()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.setNoteLocalAudioPath(noteID: voiceNoteID, localAudioPath: "/tmp/cached-note.m4a")

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.localAudioPath == "/tmp/cached-note.m4a")
        #expect(try await engine.pendingOutboxCount() == 0)

        try await engine.deleteNoteLocally(noteID: voiceNoteID)
        await #expect(throws: APIError.self) {
            try await engine.setNoteLocalAudioPath(noteID: voiceNoteID, localAudioPath: "/tmp/should-fail.m4a")
        }
    }

    @Test
    func applyGeneratedReflectionPersistsReflectionAndPreservesPendingLocalActionToggle() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000451"
        let reflectionID = "01950000-0000-7000-8000-000000000452"
        let checkedActionID = "01950000-0000-7000-8000-000000000453"
        let newActionID = "01950000-0000-7000-8000-000000000454"

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant", syncSeq: 10))
        seedContext.insert(
            LocalReflectionAction(
                id: checkedActionID,
                userBookID: bookID,
                text: "Try give-first approach",
                isCompleted: false,
                updatedAt: Self.fixedNow.addingTimeInterval(-30),
                syncSeq: 20
            )
        )
        try seedContext.save()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow.addingTimeInterval(60) }
        )

        // User checks off action offline before a slightly older reflection payload arrives.
        try await engine.updateActionLocally(UpdateActionMutation(id: checkedActionID, isCompleted: true))

        let generated = GenerateReflectionResult(
            reflection: ReflectionDTO(
                id: reflectionID,
                userBookID: bookID,
                version: 2,
                status: .ready,
                whatStayed: "Strategic giving creates lasting trust.",
                whereStuck: "Boundaries for givers.",
                ahaMoments: "Givers are strategic, not passive.",
                personalConnections: "Applies to my current team.",
                summaryShort: "Balanced generosity.",
                sourceNotesWatermark: 50,
                generatedAt: Self.fixedNow,
                stale: false,
                updatedAt: Self.fixedNow,
                syncSeq: 60
            ),
            actions: [
                ReflectionActionDTO(
                    id: checkedActionID,
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: "Try give-first approach",
                    isCompleted: false,
                    sortOrder: 0,
                    updatedAt: Self.fixedNow,
                    syncSeq: 61
                ),
                ReflectionActionDTO(
                    id: newActionID,
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: "Review team boundaries",
                    isCompleted: false,
                    sortOrder: 1,
                    updatedAt: Self.fixedNow,
                    syncSeq: 62
                ),
            ],
            queued: false
        )

        try await engine.applyGeneratedReflection(generated)

        let readContext = ModelContext(container)
        let reflection = try #require(try readContext.fetch(FetchDescriptor<LocalReflection>()).first)
        #expect(reflection.whatStayed == "Strategic giving creates lasting trust.")
        #expect(reflection.version == 2)

        let actions = try readContext.fetch(FetchDescriptor<LocalReflectionAction>(sortBy: [SortDescriptor(\.sortOrder)]))
        #expect(actions.count == 2)
        #expect(actions[0].isCompleted == true)
        #expect(actions[1].text == "Review team boundaries")
    }

    @Test
    func updateProfileLocallyCreatesLocalProfileWhenStoreHasNoProfileYet() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.updateProfileLocally(
            UpdateMeMutation(
                displayName: "Olga Updated",
                roleHeadline: .set("HR leader"),
                bio: .set("Reflecting on books."),
                focusSkills: ["Leadership", "Habits"]
            )
        )

        let readContext = ModelContext(container)
        let saved = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(saved.displayName == "Olga Updated")
        #expect(saved.roleHeadline == "HR leader")
        #expect(saved.bio == "Reflecting on books.")
        #expect(saved.focusSkillNames == ["Leadership", "Habits"])
        #expect(try await engine.pendingOutboxCount() == 1)
    }

    @Test
    func voiceTranscriptionMonthlyQuotaErrorMarksNoteFailedWithoutRetrying() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000411"
        let noteID = "01950000-0000-7000-8000-000000000412"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "quota-voice-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let apiClient = FakeAPIClient(
            enqueueTranscriptionHandler: { _, _ throws(APIError) in
                throw APIError.resourceExhausted("monthly ai quota exceeded: monthly voice transcription limit reached")
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.addBookLocally(AddBookMutation(id: bookID, title: "Deep Work", author: "Cal Newport"))
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: noteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 45,
                audioSizeBytes: 2,
                waveformPeaks: [0.5],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000413"
            )
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.pendingOutboxCount == 0)

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.transcriptionStatus == .failed)
        #expect(note.transcriptionError?.contains("monthly voice transcription limit reached") == true)
    }

    @Test
    func applyBillingSyncPersistsProEntitlementAndUpdatesProfileQuota() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: "01950000-0000-7000-8000-000000000001", displayName: "Olga"))
        try seedContext.save()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )
        let expiry = Self.fixedNow.addingTimeInterval(86_400 * 30)
        try await engine.applyBillingSync(
            BillingSyncResult(
                entitlement: EntitlementInfo(
                    tier: .pro,
                    status: .active,
                    expiresAt: expiry,
                    willRenew: true,
                    updatedAt: Self.fixedNow
                ),
                quota: QuotaInfo(
                    voiceMinutesUsed: 12.5,
                    voiceMinutesLimit: 300,
                    reflectionsUsed: 3,
                    reflectionsLimit: 150
                )
            )
        )

        let readContext = ModelContext(container)
        let entitlement = try #require(try readContext.fetch(FetchDescriptor<LocalEntitlement>()).first)
        #expect(entitlement.tier == .pro)
        #expect(entitlement.status == .active)
        #expect(entitlement.willRenew == true)
        #expect(entitlement.expiresAt == expiry)

        let profile = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(profile.voiceMinutesLimit == 300)
        #expect(profile.reflectionsLimit == 150)
        #expect(profile.voiceMinutesUsed == 12.5)
    }

    @Test
    func applyBillingSyncRejectsStaleGenerationAfterGDPRWipe() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        let generationBeforeWipe = await engine.currentGeneration()
        try await engine.wipeAllLocalData()

        await #expect(throws: APIError.cancelled) {
            try await engine.applyBillingSync(
                BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active),
                    quota: QuotaInfo()
                ),
                expectedGeneration: generationBeforeWipe
            )
        }

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalEntitlement>()) == 0)
    }

    @Test
    func wipeAllLocalDataRemovesPersistedRecordsAndLocalAudioFilesForGDPR() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "gdpr-wipe-\(UUID().uuidString).m4a")
        let tempCoverURL = FileManager.default.temporaryDirectory.appending(path: "gdpr-wipe-cover-\(UUID().uuidString).jpg")
        try Data([0xAA, 0xBB]).write(to: tempAudioURL)
        try Data([0xFF, 0xD8]).write(to: tempCoverURL)
        defer {
            try? FileManager.default.removeItem(at: tempAudioURL)
            try? FileManager.default.removeItem(at: tempCoverURL)
        }

        let bookID = "01950000-0000-7000-8000-000000000401"
        let reflectionID = "01950000-0000-7000-8000-000000000404"
        let actionID = "01950000-0000-7000-8000-000000000405"
        let skillID = "01950000-0000-7000-8000-000000000406"
        let snapshotID = "01950000-0000-7000-8000-000000000407"
        let apiClient = FakeAPIClient(
            pullDeltaHandler: { _, _ in
                DeltaPageDTO(
                    nextCursor: 50,
                    hasMore: false,
                    serverTime: Self.fixedNow,
                    skills: [UserSkillInfo(id: skillID, name: "Systems Thinking", updatedAt: Self.fixedNow, syncSeq: 41)],
                    reflections: [
                        ReflectionDTO(
                            id: reflectionID,
                            userBookID: bookID,
                            version: 1,
                            status: .ready,
                            whatStayed: "Mental models",
                            summaryShort: "Summary",
                            updatedAt: Self.fixedNow,
                            syncSeq: 42
                        ),
                    ],
                    actions: [
                        ReflectionActionDTO(
                            id: actionID,
                            userBookID: bookID,
                            reflectionID: reflectionID,
                            text: "Apply leverage points",
                            updatedAt: Self.fixedNow,
                            syncSeq: 43
                        ),
                    ],
                    insightSnapshots: [
                        InsightSnapshotDTO(
                            id: snapshotID,
                            period: .year,
                            status: .ready,
                            keyInsight: "Consistent deep reading",
                            updatedAt: Self.fixedNow,
                            syncSeq: 44
                        ),
                    ],
                    profile: ReaderProfile(
                        id: "01950000-0000-7000-8000-000000000499",
                        displayName: "Ada",
                        aiConsentAt: Self.fixedNow,
                        entitlement: EntitlementInfo(tier: .pro, status: .active)
                    ),
                    entitlement: EntitlementInfo(tier: .pro, status: .active)
                )
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        // Populate all 10 SwiftData models plus local cover and audio files on disk.
        _ = try await engine.syncNow(ignoreBackoff: true)
        try await engine.addBookLocally(
            AddBookMutation(id: bookID, title: "Atomic Habits", author: "James Clear"),
            customCoverLocalPath: tempCoverURL.path
        )
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: "01950000-0000-7000-8000-000000000402",
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 12,
                audioSizeBytes: 2,
                waveformPeaks: [0.5],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: "01950000-0000-7000-8000-000000000403"
            )
        )

        let preWipeContext = ModelContext(container)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalBook>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalSkill>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalNote>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalReflection>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalReflectionAction>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalInsightSnapshot>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalEntitlement>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalReaderProfile>()) == 1)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 2)
        try #require(try preWipeContext.fetchCount(FetchDescriptor<LocalSyncState>()) == 1)
        try #require(FileManager.default.fileExists(atPath: tempAudioURL.path) == true)
        try #require(FileManager.default.fileExists(atPath: tempCoverURL.path) == true)

        try await engine.wipeAllLocalData()

        let verificationContext = ModelContext(container)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalSkill>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalNote>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalReflection>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalReflectionAction>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalInsightSnapshot>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalEntitlement>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalReaderProfile>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 0)
        #expect(try verificationContext.fetchCount(FetchDescriptor<LocalSyncState>()) == 0)
        #expect(FileManager.default.fileExists(atPath: tempAudioURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: tempCoverURL.path) == false)
    }

    @Test
    func awaitingConsentOutboxPausesDuringNormalSyncAndResumesWhenConsentGranted() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000501"
        let voiceNoteID = "01950000-0000-7000-8000-000000000502"
        let transcribeIdemKey = "01950000-0000-7000-8000-000000000503"
        let tempAudioURL = FileManager.default.temporaryDirectory.appending(path: "consent-pause-\(UUID().uuidString).m4a")
        try Data([0x10, 0x20, 0x30]).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let apiClient = FakeAPIClient(
            enqueueTranscriptionHandler: { _, _ throws(APIError) in
                throw .consentRequired
            }
        )
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: tempAudioURL.path,
                audioDurationSec: 20,
                audioSizeBytes: 3,
                waveformPeaks: [0.3, 0.7],
                createdAt: Self.fixedNow,
                transcribeIdempotencyKey: transcribeIdemKey
            )
        )

        // First sync hits .consentRequired and parks the entry in .awaitingConsent.
        let parkedReport = try await engine.syncNow(ignoreBackoff: true)
        try #require(parkedReport.flushedCount == 0)
        try #require(parkedReport.pendingOutboxCount == 1)
        let readContext = ModelContext(container)
        let parkedEntry = try #require(try readContext.fetch(FetchDescriptor<LocalOutboxEntry>()).first)
        #expect(parkedEntry.status == .awaitingConsent)
        #expect(await apiClient.calls.filter { $0.procedure == "EnqueueNoteTranscription" }.count == 1)

        // Normal background sync (ignoreBackoff: false) must skip parked .awaitingConsent entries.
        let pausedReport = try await engine.syncNow(ignoreBackoff: false)
        #expect(pausedReport.flushedCount == 0)
        #expect(pausedReport.pendingOutboxCount == 1)
        #expect(await apiClient.calls.filter { $0.procedure == "EnqueueNoteTranscription" }.count == 1)

        // Once AI consent is granted, syncNow(ignoreBackoff: true) resumes with the same idempotency key.
        await apiClient.setEnqueueTranscriptionHandler { noteID, _ in
            NoteDTO(id: noteID, userBookID: bookID, kind: .voice, transcriptionStatus: .processing, updatedAt: Self.fixedNow, syncSeq: 60)
        }
        let resumedReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(resumedReport.flushedCount == 1)
        #expect(resumedReport.pendingOutboxCount == 0)

        let enqueueCalls = await apiClient.calls.filter { $0.procedure == "EnqueueNoteTranscription" }
        #expect(enqueueCalls.count == 2)
        #expect(enqueueCalls[0].idempotencyKey == transcribeIdemKey)
        #expect(enqueueCalls[1].idempotencyKey == transcribeIdemKey)
    }
}

private actor AsyncGate {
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
