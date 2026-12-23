import Foundation

public struct StatelessBookNoteInput: Sendable, Equatable {
    public let id: String
    public let kind: NoteKindValue
    public let content: String
    public let createdAt: Date?

    public init(
        id: String = "",
        kind: NoteKindValue,
        content: String,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.content = content
        self.createdAt = createdAt
    }
}
