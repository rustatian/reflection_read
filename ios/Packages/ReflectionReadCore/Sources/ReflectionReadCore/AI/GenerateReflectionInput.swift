import Foundation

public struct GenerateReflectionInput: Sendable, Equatable {
    public let profile: StatelessReaderProfileInput
    public let bookTitle: String
    public let bookAuthor: String
    public let bookSkills: [String]
    public let notes: [StatelessBookNoteInput]
    public let priorReflections: [StatelessPriorReflectionInput]
    public let existingActions: [String]
    public let existingThemes: [ExistingReflectionThemeInput]
    public let reflectAnswers: [StatelessReflectAnswerInput]
    public let skipSuggestedActions: Bool

    public init(
        profile: StatelessReaderProfileInput,
        bookTitle: String,
        bookAuthor: String,
        bookSkills: [String] = [],
        notes: [StatelessBookNoteInput],
        priorReflections: [StatelessPriorReflectionInput] = [],
        existingActions: [String] = [],
        existingThemes: [ExistingReflectionThemeInput] = [],
        reflectAnswers: [StatelessReflectAnswerInput] = [],
        skipSuggestedActions: Bool = false
    ) {
        self.profile = profile
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.bookSkills = bookSkills
        self.notes = notes
        self.priorReflections = priorReflections
        self.existingActions = existingActions
        self.existingThemes = existingThemes
        self.reflectAnswers = reflectAnswers
        self.skipSuggestedActions = skipSuggestedActions
    }
}
