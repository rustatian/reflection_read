import Foundation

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
