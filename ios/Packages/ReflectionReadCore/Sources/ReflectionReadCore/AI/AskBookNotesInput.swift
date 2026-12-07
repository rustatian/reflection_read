import Foundation

public struct AskBookNotesInput: Sendable, Equatable {
    public let bookTitle: String
    public let bookAuthor: String
    public let question: String
    public let notes: [AskBookNoteInput]
    public let history: [StatelessChatTurnInput]

    public init(
        bookTitle: String,
        bookAuthor: String = "",
        question: String,
        notes: [AskBookNoteInput],
        history: [StatelessChatTurnInput] = []
    ) {
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.question = question
        self.notes = notes
        self.history = history
    }
}
