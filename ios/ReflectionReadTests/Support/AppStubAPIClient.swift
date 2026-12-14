import Foundation
import ReflectionReadCore

struct AppStubAPIClient: APIClientProtocol {
    let defaultError: APIError
    let blobDownloadURLHandler: (@Sendable (String) async throws(APIError) -> SignedBlobDownloadURL)?
    let syncBillingHandler: (@Sendable () async throws(APIError) -> BillingSyncResult)?

    init(
        defaultError: APIError = .unavailable("offline"),
        blobDownloadURLHandler: (@Sendable (String) async throws(APIError) -> SignedBlobDownloadURL)? = nil,
        syncBillingHandler: (@Sendable () async throws(APIError) -> BillingSyncResult)? = nil
    ) {
        self.defaultError = defaultError
        self.blobDownloadURLHandler = blobDownloadURLHandler
        self.syncBillingHandler = syncBillingHandler
    }

    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO {
        throw defaultError
    }

    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO {
        throw defaultError
    }

    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        throw defaultError
    }

    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL {
        if let blobDownloadURLHandler {
            return try await blobDownloadURLHandler(blobID)
        }
        throw defaultError
    }

    func deleteBlob(blobID: String) async throws(APIError) {
        throw defaultError
    }

    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        throw defaultError
    }

    func getMe() async throws(APIError) -> ReaderProfile {
        throw defaultError
    }

    func deleteMe() async throws(APIError) {
        throw defaultError
    }

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        if let syncBillingHandler {
            return try await syncBillingHandler()
        }
        throw defaultError
    }
}
