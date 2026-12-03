import Foundation

public struct CreateTextNoteMutation: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let content: String
    public let createdAt: Date

    public init(
        id: String,
        userBookID: String,
        content: String,
        createdAt: Date
    ) {
        self.id = id
        self.userBookID = userBookID
        self.content = content
        self.createdAt = createdAt
    }
}
