import Foundation

public struct CreateQuoteMutation: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let text: String
    public let location: String?
    public let note: String?
    public let createdAt: Date

    public init(
        id: String,
        userBookID: String,
        text: String,
        location: String? = nil,
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.userBookID = userBookID
        self.text = text
        self.location = location
        self.note = note
        self.createdAt = createdAt
    }
}

public struct UpdateQuoteMutation: Codable, Sendable, Equatable {
    public let id: String
    public let text: String
    public let location: String?
    public let note: String?

    public init(
        id: String,
        text: String,
        location: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.text = text
        self.location = location
        self.note = note
    }
}
