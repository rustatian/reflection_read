import Foundation

public struct StatelessBookNoteInput: Sendable, Equatable {
    public let kind: NoteKindValue
    public let content: String

    public init(kind: NoteKindValue, content: String) {
        self.kind = kind
        self.content = content
    }
}
