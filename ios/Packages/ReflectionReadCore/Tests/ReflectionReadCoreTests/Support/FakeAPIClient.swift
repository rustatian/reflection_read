import Foundation
import ReflectionReadCore

actor FakeAPIClient: APIClientProtocol {
    struct RecordedCall: Sendable, Equatable {
        let procedure: String
        let detail: String
    }

    var pushRecordsHandler: @Sendable ([PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO
    var pullRecordsHandler: @Sendable (Int64, Int) async throws(APIError) -> PullRecordsPageDTO
    var initBlobUploadHandler: @Sendable (String, Int64) async throws(APIError) -> SignedUploadInfo
    var getBlobDownloadURLHandler: @Sendable (String) async throws(APIError) -> SignedBlobDownloadURL
    var deleteBlobHandler: @Sendable (String) async throws(APIError) -> Void

    private(set) var calls: [RecordedCall] = []
    private(set) var pushedBatches: [[PushRecordItemDTO]] = []
    private(set) var pullCursors: [Int64] = []
    private(set) var deletedBlobIDs: [String] = []
    private var nextSeq: Int64 = 10

    init(
        pushRecordsHandler: (@Sendable ([PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO)? = nil,
        pullRecordsHandler: @escaping @Sendable (Int64, Int) async throws(APIError) -> PullRecordsPageDTO = { cursor, _ in
            PullRecordsPageDTO(nextCursor: cursor, hasMore: false, serverTime: Date(timeIntervalSince1970: 1_800_000_000))
        },
        initBlobUploadHandler: @escaping @Sendable (String, Int64) async throws(APIError) -> SignedUploadInfo = { blobID, sizeBytes in
            SignedUploadInfo(
                objectKey: "users/01950000-0000-7000-8000-000000000099/blobs/\(blobID).enc",
                uploadURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/blobs/\(blobID).enc?sig=test")!,
                uploadHeaders: [
                    "Content-Type": "application/octet-stream",
                    "x-goog-content-length-range": "\(sizeBytes),\(sizeBytes)",
                ],
                expiresAt: Date(timeIntervalSince1970: 1_800_000_300),
                maxBytes: sizeBytes
            )
        },
        getBlobDownloadURLHandler: @escaping @Sendable (String) async throws(APIError) -> SignedBlobDownloadURL = { blobID in
            SignedBlobDownloadURL(
                downloadURL: URL(string: "https://storage.googleapis.com/reflection-read-user-media/users/u1/blobs/\(blobID).enc?dl=1")!,
                expiresAt: Date(timeIntervalSince1970: 1_800_000_900)
            )
        },
        deleteBlobHandler: @escaping @Sendable (String) async throws(APIError) -> Void = { _ in }
    ) {
        self.pushRecordsHandler = pushRecordsHandler ?? { items in
            let now = Date(timeIntervalSince1970: 1_800_000_050)
            var seq: Int64 = 100
            let committed = items.map { item -> EncryptedRecordDTO in
                seq += 1
                return EncryptedRecordDTO(
                    recordID: item.recordID,
                    version: item.version,
                    ciphertext: item.ciphertext,
                    updatedAt: now,
                    deletedAt: item.deleted ? now : nil,
                    syncSeq: seq
                )
            }
            return PushRecordsResultDTO(nextCursor: seq, committed: committed, conflicts: [], serverTime: now)
        }
        self.pullRecordsHandler = pullRecordsHandler
        self.initBlobUploadHandler = initBlobUploadHandler
        self.getBlobDownloadURLHandler = getBlobDownloadURLHandler
        self.deleteBlobHandler = deleteBlobHandler
    }

    func setPushRecordsHandler(_ handler: @escaping @Sendable ([PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO) {
        self.pushRecordsHandler = handler
    }

    func setPullRecordsHandler(_ handler: @escaping @Sendable (Int64, Int) async throws(APIError) -> PullRecordsPageDTO) {
        self.pullRecordsHandler = handler
    }

    func setInitBlobUploadHandler(_ handler: @escaping @Sendable (String, Int64) async throws(APIError) -> SignedUploadInfo) {
        self.initBlobUploadHandler = handler
    }

    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO {
        pushedBatches.append(records)
        calls.append(RecordedCall(procedure: "PushRecords", detail: "\(records.count)"))
        return try await pushRecordsHandler(records)
    }

    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO {
        pullCursors.append(cursor)
        calls.append(RecordedCall(procedure: "PullRecords", detail: "\(cursor)"))
        return try await pullRecordsHandler(cursor, limit)
    }

    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        calls.append(RecordedCall(procedure: "InitBlobUpload", detail: "\(blobID):\(sizeBytes)"))
        return try await initBlobUploadHandler(blobID, sizeBytes)
    }

    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL {
        calls.append(RecordedCall(procedure: "GetBlobDownloadURL", detail: blobID))
        return try await getBlobDownloadURLHandler(blobID)
    }

    func deleteBlob(blobID: String) async throws(APIError) {
        deletedBlobIDs.append(blobID)
        calls.append(RecordedCall(procedure: "DeleteBlob", detail: blobID))
        try await deleteBlobHandler(blobID)
    }

    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        []
    }

    func getMe() async throws(APIError) -> ReaderProfile {
        throw .unavailable("unused")
    }

    func deleteMe() async throws(APIError) {}

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        throw .unavailable("unused")
    }

    func nextSyncSeq() -> Int64 {
        nextSeq += 1
        return nextSeq
    }
}
