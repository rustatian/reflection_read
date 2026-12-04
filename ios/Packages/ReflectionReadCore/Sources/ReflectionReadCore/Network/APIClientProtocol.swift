public protocol APIClientProtocol: Sendable {
    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO
    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO
    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError)
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo
    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO
    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult
    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError)
    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError)
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO]
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String]
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo
    func deleteMe() async throws(APIError)
    func exportMyData() async throws(APIError) -> DataExportArchive
    func syncBilling() async throws(APIError) -> BillingSyncResult
}
