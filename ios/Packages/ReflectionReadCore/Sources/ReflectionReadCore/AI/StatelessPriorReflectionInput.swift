import Foundation

public struct StatelessPriorReflectionInput: Sendable, Equatable {
    public let bookTitle: String
    public let bookAuthor: String
    public let summaryShort: String

    public init(bookTitle: String, bookAuthor: String, summaryShort: String) {
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.summaryShort = summaryShort
    }
}
