public protocol APIClientProtocol: Sendable {
    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO
    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO
    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo
    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL
    func deleteBlob(blobID: String) async throws(APIError)
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO]
    func getMe() async throws(APIError) -> ReaderProfile
    func deleteMe() async throws(APIError)
    func syncBilling() async throws(APIError) -> BillingSyncResult
}
