import Foundation

public struct AskBookNotesQuote: Sendable, Equatable {
    public let noteID: String
    public let quote: String

    public init(noteID: String, quote: String) {
        self.noteID = noteID
        self.quote = quote
    }
}
