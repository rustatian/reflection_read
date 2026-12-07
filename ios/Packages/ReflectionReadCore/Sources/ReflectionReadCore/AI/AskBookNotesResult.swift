import Foundation

public struct AskBookNotesResult: Sendable, Equatable {
    public let answer: String
    public let directQuotes: [AskBookNotesQuote]
    public let relatedNoteIDs: [String]
    public let insufficientNotes: Bool

    public init(
        answer: String,
        directQuotes: [AskBookNotesQuote],
        relatedNoteIDs: [String],
        insufficientNotes: Bool
    ) {
        self.answer = answer
        self.directQuotes = directQuotes
        self.relatedNoteIDs = relatedNoteIDs
        self.insufficientNotes = insufficientNotes
    }
}
