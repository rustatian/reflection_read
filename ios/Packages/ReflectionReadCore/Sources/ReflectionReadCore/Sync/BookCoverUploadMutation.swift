import Foundation

public struct BookCoverUploadMutation: Codable, Sendable, Equatable {
    public let userBookID: String
    public let localFilePath: String

    public init(
        userBookID: String,
        localFilePath: String
    ) {
        self.userBookID = userBookID
        self.localFilePath = localFilePath
    }
}
