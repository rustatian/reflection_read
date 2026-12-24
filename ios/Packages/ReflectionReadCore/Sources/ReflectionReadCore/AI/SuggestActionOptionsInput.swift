import Foundation

public struct SuggestActionOptionsInput: Sendable, Equatable {
    public let profile: StatelessReaderProfileInput
    public let bookTitle: String
    public let bookAuthor: String
    public let notes: [StatelessBookNoteInput]
    public let reflectAnswers: [StatelessReflectAnswerInput]
    public let existingActions: [String]

    public init(
        profile: StatelessReaderProfileInput = StatelessReaderProfileInput(),
        bookTitle: String,
        bookAuthor: String,
        notes: [StatelessBookNoteInput],
        reflectAnswers: [StatelessReflectAnswerInput] = [],
        existingActions: [String] = []
    ) {
        self.profile = profile
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.notes = notes
        self.reflectAnswers = reflectAnswers
        self.existingActions = existingActions
    }
}
