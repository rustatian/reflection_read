import AVFoundation
import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
@testable import ReflectionRead

@MainActor
struct VoiceNotesFlowTests {
    @Test
    func textNoteCreateEditAndDeletePersistOfflineAndQueueOutbox() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "notes-flow-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: NotesStubAPIClient(),
            mediaClient: NotesStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let bookID = try await coordinator.addBook(
            AddBookMutation(id: UUIDv7.generate(), title: "Give and Take", author: "Adam Grant"),
            coverURLString: nil,
            coverUpload: nil
        )
        let noteID = UUIDv7.generate()
        _ = try await coordinator.createTextNote(
            CreateTextNoteMutation(
                id: noteID,
                userBookID: bookID,
                content: "Initial thought",
                createdAt: Date()
            )
        )
        try await coordinator.updateNote(noteID: noteID, content: "Edited thought")

        let readContext = ModelContext(container)
        let savedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(savedNote.content == "Edited thought")
        #expect(savedNote.kind == .text)
        let bookAfterCreate = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(bookAfterCreate.notesCount == 1)

        try await coordinator.deleteNote(noteID: noteID)
        let deletedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(deletedNote.deletedAt != nil)
        let bookAfterDelete = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(bookAfterDelete.notesCount == 0)
    }

    @Test
    func secondaryDeviceDownloadCachesAudioFileLocallyAndUpdatesSwiftData() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "notes-download-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000811"
        let noteID = "01950000-0000-7000-8000-000000000812"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant", syncSeq: 10))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .voice,
                content: "Synced from another device",
                waveformPeaks: Array(repeating: 0.5, count: 40),
                audioDurationSec: 20,
                audioSizeBytes: 6400,
                localAudioPath: nil,
                transcriptionStatus: .ready,
                syncSeq: 20
            )
        )
        try seedContext.save()

        let audioStore = VoiceAudioFileStore(baseDirectory: tempDir)
        let downloadedURLs = Mutex<[URL]>([])
        let mediaClient = NotesStubMediaClient(downloadHandler: { remoteURL, destinationURL in
            downloadedURLs.withLock { $0.append(remoteURL) }
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data([0x00, 0x01, 0x02, 0x03]).write(to: destinationURL)
        })
        let apiClient = NotesStubAPIClient(
            audioURLHandler: { id in
                SignedAudioURL(
                    audioURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/audio/\(id).m4a?sig=ok")!,
                    expiresAt: Date().addingTimeInterval(900)
                )
            }
        )
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: audioStore
        )

        let cachedURL = try await coordinator.downloadVoiceNoteAudio(noteID: noteID)
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))
        #expect(downloadedURLs.withLock { $0.count } == 1)

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.localAudioPath == cachedURL.path)

        await coordinator.wipeLocalData()
        #expect(FileManager.default.fileExists(atPath: cachedURL.path) == false)
    }

    @Test
    func voiceRecorderSettingsEncode32KbpsMonoAAC() {
        let settings = VoiceRecorderController.aacRecordingSettings
        #expect(settings[AVFormatIDKey] as? AudioFormatID == kAudioFormatMPEG4AAC)
        #expect(settings[AVNumberOfChannelsKey] as? Int == 1)
        #expect(settings[AVEncoderBitRateKey] as? Int == 32_000)
        #expect((settings[AVSampleRateKey] as? Double ?? 0) >= 16_000)
    }

    @Test
    func audioPlayerDeduplicatesInFlightDownloadAndCancelsOnSecondTap() async throws {
        let gate = PlaybackTestGate()
        let downloadCount = Mutex<Int>(0)
        let tempFile = FileManager.default.temporaryDirectory.appending(path: "unused-download-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let player = VoiceAudioPlayerController { _ throws(APIError) in
            downloadCount.withLock { $0 += 1 }
            await gate.signalStartedAndWaitToResume()
            return tempFile
        }

        let firstPlay = Task {
            await player.togglePlayback(noteID: "n1", localAudioPath: nil)
        }
        await gate.waitUntilStarted()
        #expect(player.loadingNoteID == "n1")

        // Second tap while downloading cancels the pending download instead of starting a duplicate one.
        await player.togglePlayback(noteID: "n1", localAudioPath: nil)
        await gate.resume()
        await firstPlay.value

        #expect(downloadCount.withLock { $0 } == 1)
        #expect(player.loadingNoteID == nil)
        #expect(player.playingNoteID == nil)
    }

    @Test
    func audioPlayerPlaysPausesSeeksAndStopsLocalRecording() async throws {
        let tempWAV = FileManager.default.temporaryDirectory.appending(path: "local-tone-\(UUID().uuidString).wav")
        try Self.writeSilentWAVFile(to: tempWAV, durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        let player = VoiceAudioPlayerController { _ throws(APIError) in
            throw .unavailable("should play locally without downloading")
        }

        await player.togglePlayback(noteID: "local-1", localAudioPath: tempWAV.path)
        #expect(player.playingNoteID == "local-1")
        #expect(player.isPlaying == true)
        #expect(player.duration >= 1.5)

        player.seek(noteID: "local-1", fraction: 0.5)
        #expect(player.progress >= 0.45 && player.progress <= 0.55)

        await player.togglePlayback(noteID: "local-1", localAudioPath: tempWAV.path)
        #expect(player.isPlaying == false)
        #expect(player.playingNoteID == "local-1")

        player.stop()
        #expect(player.playingNoteID == nil)
        #expect(player.progress == 0)
    }

    @Test
    func downloadVoiceNoteAudioRemovesFileWhenNoteIsAlreadyDeleted() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "deleted-download-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let noteID = "01950000-0000-7000-8000-000000000899"
        let audioStore = VoiceAudioFileStore(baseDirectory: tempDir)
        let expectedPath = try audioStore.audioFileURL(noteID: noteID).path

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: NotesStubAPIClient(audioURLHandler: { id in
                SignedAudioURL(
                    audioURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/audio/\(id).m4a?sig=ok")!,
                    expiresAt: Date().addingTimeInterval(900)
                )
            }),
            mediaClient: NotesStubMediaClient(downloadHandler: { _, destinationURL in
                try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([0xAA, 0xBB]).write(to: destinationURL)
            }),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: audioStore
        )

        await #expect(throws: APIError.self) {
            _ = try await coordinator.downloadVoiceNoteAudio(noteID: noteID)
        }
        #expect(FileManager.default.fileExists(atPath: expectedPath) == false)
    }

    private static func writeSilentWAVFile(to url: URL, durationSeconds: Double) throws {
        let sampleRate: UInt32 = 8000
        let numSamples = UInt32(Double(sampleRate) * durationSeconds)
        let dataSize = numSamples * 2
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(withUnsafeBytes(of: (36 + dataSize).littleEndian) { Data($0) })
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: (sampleRate * 2).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(2).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(16).littleEndian) { Data($0) })
        data.append(contentsOf: "data".utf8)
        data.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        data.append(Data(count: Int(dataSize)))
        try data.write(to: url)
    }
}

private actor PlaybackTestGate {
    private var started = false
    private var resumed = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func signalStartedAndWaitToResume() async {
        started = true
        for waiter in startedWaiters { waiter.resume() }
        startedWaiters.removeAll()
        if resumed { return }
        await withCheckedContinuation { resumeWaiters.append($0) }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func resume() {
        resumed = true
        for waiter in resumeWaiters { waiter.resume() }
        resumeWaiters.removeAll()
    }
}

private struct NotesStubAPIClient: APIClientProtocol {
    var audioURLHandler: @Sendable (String) async throws(APIError) -> SignedAudioURL = { _ throws(APIError) in
        throw .unavailable("offline")
    }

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
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { try await audioURLHandler(noteID) }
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

private struct NotesStubMediaClient: MediaTransferClientProtocol {
    var downloadHandler: @Sendable (URL, URL) throws -> Void = { _, _ in }

    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        do {
            try downloadHandler(remoteURL, destinationURL)
        } catch {
            throw .unavailable("download failed")
        }
    }
}
