import Foundation
import ReflectionReadCore

actor FakeAPIClient: APIClientProtocol {
    struct RecordedCall: Sendable, Equatable {
        let procedure: String
        let entityID: String
        let idempotencyKey: String?
    }

    var pullDeltaHandler: @Sendable (Int64, Int) async throws(APIError) -> DeltaPageDTO
    var addBookHandler: @Sendable (AddBookMutation, String) async throws(APIError) -> UserBookDTO
    var updateBookHandler: @Sendable (UpdateBookMutation, String) async throws(APIError) -> UserBookDTO
    var deleteBookHandler: @Sendable (String, String) async throws(APIError) -> Void
    var initBookCoverUploadHandler: @Sendable (String, String, Int64, String) async throws(APIError) -> SignedUploadInfo
    var createTextNoteHandler: @Sendable (CreateTextNoteMutation, String) async throws(APIError) -> NoteDTO
    var initVoiceNoteHandler: @Sendable (VoiceNoteUploadMutation, String) async throws(APIError) -> VoiceNoteInitResult
    var updateNoteHandler: @Sendable (String, String, String) async throws(APIError) -> NoteDTO
    var deleteNoteHandler: @Sendable (String, String) async throws(APIError) -> Void
    var enqueueTranscriptionHandler: @Sendable (String, String) async throws(APIError) -> NoteDTO
    var createActionHandler: @Sendable (CreateBookActionMutation, String) async throws(APIError) -> ReflectionActionDTO
    var updateActionHandler: @Sendable (UpdateActionMutation, String) async throws(APIError) -> ReflectionActionDTO
    var deleteActionHandler: @Sendable (String, String) async throws(APIError) -> Void
    var updateMeHandler: @Sendable (UpdateMeMutation) async throws(APIError) -> ReaderProfile

    private(set) var calls: [RecordedCall] = []
    private(set) var pullCursors: [Int64] = []

    init(
        pullDeltaHandler: @escaping @Sendable (Int64, Int) async throws(APIError) -> DeltaPageDTO = { cursor, _ in
            DeltaPageDTO(nextCursor: cursor, hasMore: false, serverTime: Date(timeIntervalSince1970: 1_800_000_000))
        },
        addBookHandler: @escaping @Sendable (AddBookMutation, String) async throws(APIError) -> UserBookDTO = { mutation, _ in
            UserBookDTO(
                id: mutation.id,
                catalogBookID: mutation.catalogBookID,
                title: mutation.title,
                author: mutation.author,
                publishedYear: mutation.publishedYear,
                pageCount: mutation.pageCount,
                currentPage: mutation.currentPage,
                status: mutation.status,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_010),
                syncSeq: 10
            )
        },
        updateBookHandler: @escaping @Sendable (UpdateBookMutation, String) async throws(APIError) -> UserBookDTO = { mutation, _ in
            UserBookDTO(
                id: mutation.id,
                title: mutation.title ?? "Book",
                author: mutation.author ?? "Author",
                currentPage: mutation.currentPage ?? 0,
                status: mutation.status ?? .reading,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_020),
                syncSeq: 20
            )
        },
        deleteBookHandler: @escaping @Sendable (String, String) async throws(APIError) -> Void = { _, _ in },
        initBookCoverUploadHandler: @escaping @Sendable (String, String, Int64, String) async throws(APIError) -> SignedUploadInfo = { bookID, contentType, _, _ in
            SignedUploadInfo(
                objectKey: "users/u1/covers/\(bookID).jpg",
                uploadURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/covers/\(bookID).jpg?sig=test")!,
                uploadHeaders: ["Content-Type": contentType, "x-goog-content-length-range": "1,5242880"],
                expiresAt: Date(timeIntervalSince1970: 1_800_000_300),
                maxBytes: 5_242_880
            )
        },
        createTextNoteHandler: @escaping @Sendable (CreateTextNoteMutation, String) async throws(APIError) -> NoteDTO = { mutation, _ in
            NoteDTO(
                id: mutation.id,
                userBookID: mutation.userBookID,
                kind: .text,
                content: mutation.content,
                createdAt: mutation.createdAt,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_030),
                syncSeq: 30
            )
        },
        initVoiceNoteHandler: @escaping @Sendable (VoiceNoteUploadMutation, String) async throws(APIError) -> VoiceNoteInitResult = { mutation, _ in
            VoiceNoteInitResult(
                note: NoteDTO(
                    id: mutation.id,
                    userBookID: mutation.userBookID,
                    kind: .voice,
                    waveformPeaks: mutation.waveformPeaks,
                    audioDurationSec: mutation.audioDurationSec,
                    audioSizeBytes: mutation.audioSizeBytes,
                    transcriptionStatus: .pendingUpload,
                    createdAt: mutation.createdAt,
                    updatedAt: Date(timeIntervalSince1970: 1_800_000_040),
                    syncSeq: 40
                ),
                upload: SignedUploadInfo(
                    objectKey: "users/u1/audio/\(mutation.id).m4a",
                    uploadURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/audio/\(mutation.id).m4a?sig=test")!,
                    uploadHeaders: ["Content-Type": "audio/mp4", "x-goog-content-length-range": "1,2097152"],
                    expiresAt: Date(timeIntervalSince1970: 1_800_000_300),
                    maxBytes: 2_097_152
                )
            )
        },
        updateNoteHandler: @escaping @Sendable (String, String, String) async throws(APIError) -> NoteDTO = { id, content, _ in
            NoteDTO(id: id, userBookID: "01950000-0000-7000-8000-000000000001", kind: .text, content: content, updatedAt: Date(timeIntervalSince1970: 1_800_000_045), syncSeq: 45)
        },
        deleteNoteHandler: @escaping @Sendable (String, String) async throws(APIError) -> Void = { _, _ in },
        enqueueTranscriptionHandler: @escaping @Sendable (String, String) async throws(APIError) -> NoteDTO = { noteID, _ in
            NoteDTO(
                id: noteID,
                userBookID: "01950000-0000-7000-8000-000000000001",
                kind: .voice,
                transcriptionStatus: .processing,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_050),
                syncSeq: 50
            )
        },
        createActionHandler: @escaping @Sendable (CreateBookActionMutation, String) async throws(APIError) -> ReflectionActionDTO = { mutation, _ in
            ReflectionActionDTO(
                id: mutation.id,
                userBookID: mutation.userBookID,
                reflectionID: mutation.reflectionID,
                text: mutation.text,
                isUserEdited: true,
                sortOrder: mutation.sortOrder,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_060),
                syncSeq: 60
            )
        },
        updateActionHandler: @escaping @Sendable (UpdateActionMutation, String) async throws(APIError) -> ReflectionActionDTO = { mutation, _ in
            ReflectionActionDTO(
                id: mutation.id,
                userBookID: "01950000-0000-7000-8000-000000000001",
                text: mutation.text ?? "Action",
                isCompleted: mutation.isCompleted ?? false,
                isUserEdited: mutation.isUserEdited ?? false,
                sortOrder: mutation.sortOrder ?? 0,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_070),
                syncSeq: 70
            )
        },
        deleteActionHandler: @escaping @Sendable (String, String) async throws(APIError) -> Void = { _, _ in },
        updateMeHandler: @escaping @Sendable (UpdateMeMutation) async throws(APIError) -> ReaderProfile = { mutation in
            ReaderProfile(id: "01950000-0000-7000-8000-000000000099", displayName: mutation.displayName ?? "Olga")
        }
    ) {
        self.pullDeltaHandler = pullDeltaHandler
        self.addBookHandler = addBookHandler
        self.updateBookHandler = updateBookHandler
        self.deleteBookHandler = deleteBookHandler
        self.initBookCoverUploadHandler = initBookCoverUploadHandler
        self.createTextNoteHandler = createTextNoteHandler
        self.initVoiceNoteHandler = initVoiceNoteHandler
        self.updateNoteHandler = updateNoteHandler
        self.deleteNoteHandler = deleteNoteHandler
        self.enqueueTranscriptionHandler = enqueueTranscriptionHandler
        self.createActionHandler = createActionHandler
        self.updateActionHandler = updateActionHandler
        self.deleteActionHandler = deleteActionHandler
        self.updateMeHandler = updateMeHandler
    }

    func setPullDeltaHandler(_ handler: @escaping @Sendable (Int64, Int) async throws(APIError) -> DeltaPageDTO) {
        self.pullDeltaHandler = handler
    }

    func setAddBookHandler(_ handler: @escaping @Sendable (AddBookMutation, String) async throws(APIError) -> UserBookDTO) {
        self.addBookHandler = handler
    }

    func setEnqueueTranscriptionHandler(_ handler: @escaping @Sendable (String, String) async throws(APIError) -> NoteDTO) {
        self.enqueueTranscriptionHandler = handler
    }

    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO {
        pullCursors.append(cursor)
        calls.append(RecordedCall(procedure: "PullDelta", entityID: "\(cursor)", idempotencyKey: nil))
        return try await pullDeltaHandler(cursor, limit)
    }

    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO {
        calls.append(RecordedCall(procedure: "AddBook", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await addBookHandler(mutation, idempotencyKey)
    }

    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO {
        calls.append(RecordedCall(procedure: "UpdateBook", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await updateBookHandler(mutation, idempotencyKey)
    }

    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) {
        calls.append(RecordedCall(procedure: "DeleteBook", entityID: id, idempotencyKey: idempotencyKey))
        try await deleteBookHandler(id, idempotencyKey)
    }

    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo {
        calls.append(RecordedCall(procedure: "InitBookCoverUpload", entityID: userBookID, idempotencyKey: idempotencyKey))
        return try await initBookCoverUploadHandler(userBookID, contentType, sizeBytes, idempotencyKey)
    }

    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append(RecordedCall(procedure: "CreateTextNote", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await createTextNoteHandler(mutation, idempotencyKey)
    }

    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult {
        calls.append(RecordedCall(procedure: "InitVoiceNote", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await initVoiceNoteHandler(mutation, idempotencyKey)
    }

    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append(RecordedCall(procedure: "UpdateNote", entityID: id, idempotencyKey: idempotencyKey))
        return try await updateNoteHandler(id, content, idempotencyKey)
    }

    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) {
        calls.append(RecordedCall(procedure: "DeleteNote", entityID: id, idempotencyKey: idempotencyKey))
        try await deleteNoteHandler(id, idempotencyKey)
    }

    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        calls.append(RecordedCall(procedure: "EnqueueNoteTranscription", entityID: noteID, idempotencyKey: idempotencyKey))
        return try await enqueueTranscriptionHandler(noteID, idempotencyKey)
    }

    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL {
        throw .unavailable("unused")
    }

    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult {
        throw .unavailable("unused")
    }

    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO {
        calls.append(RecordedCall(procedure: "CreateBookAction", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await createActionHandler(mutation, idempotencyKey)
    }

    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO {
        calls.append(RecordedCall(procedure: "UpdateAction", entityID: mutation.id, idempotencyKey: idempotencyKey))
        return try await updateActionHandler(mutation, idempotencyKey)
    }

    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) {
        calls.append(RecordedCall(procedure: "DeleteAction", entityID: id, idempotencyKey: idempotencyKey))
        try await deleteActionHandler(id, idempotencyKey)
    }

    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        []
    }

    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
        []
    }

    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO {
        InsightsOverviewDTO(period: period, year: year ?? 2026)
    }

    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult {
        RefreshInsightsResult(snapshot: nil, queued: false)
    }

    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile {
        calls.append(RecordedCall(procedure: "UpdateMe", entityID: "me", idempotencyKey: nil))
        return try await updateMeHandler(mutation)
    }

    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        throw .unavailable("unused")
    }

    func deleteMe() async throws(APIError) {}

    func exportMyData() async throws(APIError) -> DataExportArchive {
        throw .unavailable("unused")
    }

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        throw .unavailable("unused")
    }
}
