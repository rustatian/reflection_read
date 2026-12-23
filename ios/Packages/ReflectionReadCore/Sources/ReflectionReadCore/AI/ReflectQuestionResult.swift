import Foundation

public struct ReflectQuestionResult: Sendable, Equatable {
    public let question: String
    public let relatedNoteIDs: [String]
    public let insufficientNotes: Bool

    public init(
        question: String,
        relatedNoteIDs: [String] = [],
        insufficientNotes: Bool = false
    ) {
        self.question = question
        self.relatedNoteIDs = relatedNoteIDs
        self.insufficientNotes = insufficientNotes
    }
}
