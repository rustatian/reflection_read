import Foundation
import ReflectionReadCore
import SwiftData
import Testing

private actor RecordingVoiceUploadAPIClient: APIClientProtocol {
    private(set) var calls: [String] = []
    private(set) var updatedContents: [String] = []
    var failUploadWithUnavailable = false

    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO {
        calls.append("PullDelta")
        return DeltaPageDTO(nextCursor: max(cursor, 1), hasMore: false, serverTime: Date())
    }

    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult {
        calls.append("InitVoiceNote")
        let note = NoteDTO(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .voice,
            content: "",
            waveformPeaks: mutation.waveformPeaks,
            audioDurationSec: mutation.audioDurationSec,
            audioSizeBytes: mutation.audioSizeBytes,
            transcriptionStatus: .pendingUpload,
            createdAt: mutation.createdAt,
            updatedAt: mutation.createdAt,
            syncSeq: 5
        )
        let upload = SignedUploadInfo(
            objectKey: "users/u1/audio/\(mutation.id).m4a",
            uploadURL: URL(string: "https://storage.googleapis.com/bucket/users/u1/audio/\(mutation.id).m4a")!,
            uploadHeaders: ["Content-Type": "audio/mp4"],
            expiresAt: Date().addingTimeInterval(300),
            maxBytes: 2 * 1024 * 1024
        )
        return VoiceNoteInitResult(note: note, upload: upload)
    }

    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append("UpdateNote")
        updatedContents.append(content)
        return NoteDTO(
            id: id,
            userBookID: "book-1",
            kind: .voice,
            content: content,
            transcriptionStatus: .ready,
            createdAt: Date(),
            updatedAt: Date(),
            syncSeq: 6
        )
    }

    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append("EnqueueNoteTranscription")
        return NoteDTO(
            id: noteID,
            userBookID: "book-1",
            kind: .voice,
            content: "",
            transcriptionStatus: .processing,
            createdAt: Date(),
            updatedAt: Date(),
            syncSeq: 6
        )
    }

    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("unused") }
    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("unused") }
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("unused") }
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("unused") }
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { throw .unavailable("unused") }
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult { throw .unavailable("unused") }
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) { throw .unavailable("unused") }
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { throw .unavailable("unused") }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { throw .unavailable("unused") }
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO { throw .unavailable("unused") }
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult { throw .unavailable("unused") }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unavailable("unused") }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func deleteMe() async throws(APIError) { throw .unavailable("unused") }
    func exportMyData() async throws(APIError) -> DataExportArchive { throw .unavailable("unused") }
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("unused") }
}

private final class StubVoiceMediaClient: MediaTransferClientProtocol, Sendable {
    private let shouldFail: Bool

    init(shouldFail: Bool = false) {
        self.shouldFail = shouldFail
    }

    func uploadFile(from localURL: URL, to upload: SignedUploadInfo) async throws(APIError) {
        if shouldFail {
            throw .unavailable("Simulated offline GCS failure")
        }
    }

    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        throw .unavailable("unused")
    }
}

@Suite("SyncEngine Voice Upload Local Transcript and Deduplication")
struct SyncEngineVoiceUploadTests {
    private func makeTempAudioURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-voice-\(UUID().uuidString).m4a")
        try Data("fake-aac".utf8).write(to: url)
        return url
    }

    @Test("InitVoiceNote preserves localTranscript and ready status even if GCS upload fails")
    func initVoiceNotePreservesLocalTranscriptOnTransientUploadFailure() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: "book-1", title: "DDIA", author: "Martin Kleppmann"))
        try seedContext.save()

        let audioURL = try makeTempAudioURL()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let apiClient = RecordingVoiceUploadAPIClient()
        let failingMedia = StubVoiceMediaClient(shouldFail: true)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: failingMedia
        )

        let mutation = VoiceNoteUploadMutation(
            id: "note-1",
            userBookID: "book-1",
            localAudioPath: audioURL.path,
            audioDurationSec: 15,
            audioSizeBytes: 8,
            waveformPeaks: [0.2, 0.5],
            createdAt: Date(),
            transcribeIdempotencyKey: "idem-transcribe-1",
            localTranscript: "Preserved local transcript."
        )
        try await engine.createVoiceNoteLocally(mutation)

        // Sync runs InitVoiceNote, then fails on GCS upload. Local transcript must stay intact.
        _ = try await engine.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        let notes = try readContext.fetch(FetchDescriptor<LocalNote>())
        let stored = try #require(notes.first)
        #expect(stored.content == "Preserved local transcript.")
        #expect(stored.transcriptionStatus == .ready)
        #expect(stored.syncSeq == 5)
    }

    @Test("Staged voice upload attaches transcript to pending upload without double transcription")
    func stagedVoiceUploadAttachesTranscriptWithoutDoubleTranscription() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: "book-1", title: "DDIA", author: "Martin Kleppmann"))
        try seedContext.save()

        let audioURL = try makeTempAudioURL()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let apiClient = RecordingVoiceUploadAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: StubVoiceMediaClient(),
            now: { baseTime }
        )

        let mutation = VoiceNoteUploadMutation(
            id: "note-staged",
            userBookID: "book-1",
            localAudioPath: audioURL.path,
            audioDurationSec: 20,
            audioSizeBytes: 8,
            waveformPeaks: [0.3, 0.7],
            createdAt: baseTime,
            transcribeIdempotencyKey: "idem-staged-1"
        )
        try await engine.createVoiceNoteLocally(
            mutation,
            deferUploadUntil: baseTime.addingTimeInterval(90)
        )

        // While deferred, background sync skips the upload and local note shows .processing.
        let skippedReport = try await engine.syncNow(ignoreBackoff: false)
        #expect(skippedReport.flushedCount == 0)
        #expect(await apiClient.calls == ["PullDelta"])

        // Attaching the transcript reuses the single pending upload entry instead of queuing a separate updateNote.
        try await engine.updateNoteLocally(noteID: "note-staged", content: "On-device transcript.")
        let outboxCount = try await engine.pendingOutboxCount()
        #expect(outboxCount == 1)

        // Sync now uploads audio and calls UpdateNote directly (never EnqueueNoteTranscription).
        let finalReport = try await engine.syncNow(ignoreBackoff: false)
        #expect(finalReport.flushedCount == 1)
        let calls = await apiClient.calls
        #expect(calls.contains("InitVoiceNote"))
        #expect(calls.contains("UpdateNote"))
        #expect(calls.contains("EnqueueNoteTranscription") == false)
        #expect(await apiClient.updatedContents == ["On-device transcript."])
    }

    @Test("Retry transcription reuses pending voice upload instead of queuing duplicate job")
    func retryReusesPendingVoiceUploadEntry() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: "book-1", title: "DDIA", author: "Martin Kleppmann"))
        try seedContext.save()

        let audioURL = try makeTempAudioURL()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: RecordingVoiceUploadAPIClient(),
            mediaClient: StubVoiceMediaClient(),
            now: { baseTime }
        )

        let mutation = VoiceNoteUploadMutation(
            id: "note-retry",
            userBookID: "book-1",
            localAudioPath: audioURL.path,
            audioDurationSec: 12,
            audioSizeBytes: 8,
            waveformPeaks: [0.4],
            createdAt: baseTime,
            transcribeIdempotencyKey: "idem-retry-1"
        )
        try await engine.createVoiceNoteLocally(mutation, deferUploadUntil: baseTime.addingTimeInterval(90))
        try await engine.releaseDeferredVoiceUpload(noteID: "note-retry", failureMessage: "Temporary error")
        try await engine.retryVoiceTranscriptionLocally(noteID: "note-retry")

        let outboxCount = try await engine.pendingOutboxCount()
        #expect(outboxCount == 1)
        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.transcriptionStatus == .processing)
        #expect(note.transcriptionError == nil)
    }
}
