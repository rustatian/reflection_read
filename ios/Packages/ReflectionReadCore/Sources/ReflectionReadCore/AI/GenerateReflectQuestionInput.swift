import Foundation

public struct GenerateReflectQuestionInput: Sendable, Equatable {
    public let bookTitle: String
    public let bookAuthor: String
    public let notes: [StatelessBookNoteInput]
    public let previousQuestions: [String]
    public let priorAnswers: [StatelessReflectAnswerInput]

    public init(
        bookTitle: String,
        bookAuthor: String = "",
        notes: [StatelessBookNoteInput],
        previousQuestions: [String] = [],
        priorAnswers: [StatelessReflectAnswerInput] = []
    ) {
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.notes = notes
        self.previousQuestions = previousQuestions
        self.priorAnswers = priorAnswers
    }
}
