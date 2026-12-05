import Foundation

public struct BookCoverUploadMutation: Codable, Sendable, Equatable {
    public let userBookID: String
    public let localFilePath: String
    public let sizeBytes: Int64

    public init(
        userBookID: String,
        localFilePath: String,
        sizeBytes: Int64
    ) {
        self.userBookID = userBookID
        self.localFilePath = localFilePath
        self.sizeBytes = sizeBytes
    }
}
