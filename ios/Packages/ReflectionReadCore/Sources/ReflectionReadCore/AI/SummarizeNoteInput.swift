import Foundation

public struct SummarizeNoteInput: Sendable, Equatable {
    public let content: String
    public let bookTitle: String
    public let bookAuthor: String

    public init(
        content: String,
        bookTitle: String = "",
        bookAuthor: String = ""
    ) {
        self.content = content
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
    }
}
