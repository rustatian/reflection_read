import Foundation

public struct BookCoverUploadMutation: Codable, Sendable, Equatable {
    public let userBookID: String
    public let localFilePath: String
    public let contentType: String
    public let sizeBytes: Int64
    public var signedUpload: SignedUploadInfo?
    public var coverUploaded: Bool
    public var signedURLRefreshCount: Int
    public let updateBookIdempotencyKey: String

    public init(
        userBookID: String,
        localFilePath: String,
        contentType: String = "image/jpeg",
        sizeBytes: Int64,
        signedUpload: SignedUploadInfo? = nil,
        coverUploaded: Bool = false,
        signedURLRefreshCount: Int = 0,
        updateBookIdempotencyKey: String
    ) {
        self.userBookID = userBookID
        self.localFilePath = localFilePath
        self.contentType = contentType
        self.sizeBytes = sizeBytes
        self.signedUpload = signedUpload
        self.coverUploaded = coverUploaded
        self.signedURLRefreshCount = signedURLRefreshCount
        self.updateBookIdempotencyKey = updateBookIdempotencyKey
    }
}
