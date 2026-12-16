import Foundation

public struct AskBookNotesQuote: Codable, Sendable, Equatable {
    public let noteID: String
    public let quote: String

    enum CodingKeys: String, CodingKey {
        case noteID = "note_id"
        case quote
    }

    public init(noteID: String, quote: String) {
        self.noteID = noteID
        self.quote = quote
    }
}
