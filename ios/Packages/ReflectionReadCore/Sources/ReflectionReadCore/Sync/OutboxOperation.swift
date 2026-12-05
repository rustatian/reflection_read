import Foundation

public struct EncryptedBlobUploadPayload: Codable, Sendable, Equatable {
    public let blobID: String
    public let targetEntityType: EncryptedRecordType
    public let targetEntityID: String
    public let localFilePath: String
    public var signedUpload: SignedUploadInfo?
    public var signedURLRefreshCount: Int

    public init(
        blobID: String,
        targetEntityType: EncryptedRecordType,
        targetEntityID: String,
        localFilePath: String,
        signedUpload: SignedUploadInfo? = nil,
        signedURLRefreshCount: Int = 0
    ) {
        self.blobID = blobID
        self.targetEntityType = targetEntityType
        self.targetEntityID = targetEntityID
        self.localFilePath = localFilePath
        self.signedUpload = signedUpload
        self.signedURLRefreshCount = signedURLRefreshCount
    }
}

public enum OutboxOperation: Codable, Sendable, Equatable {
    case upsertRecord(entityType: EncryptedRecordType, recordID: String)
    case deleteRecord(entityType: EncryptedRecordType, recordID: String)
    case uploadEncryptedBlob(EncryptedBlobUploadPayload)
    case deleteBlob(blobID: String)
}
