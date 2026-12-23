import Foundation

public struct SaveReflectAnswerMutation: Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let question: String
    public let answer: String
    public let relatedNoteIDs: [String]
    public let answeredAt: Date

    public init(
        id: String = UUIDv7.generate(),
        userBookID: String,
        question: String,
        answer: String,
        relatedNoteIDs: [String] = [],
        answeredAt: Date = .now
    ) {
        self.id = id
        self.userBookID = userBookID
        self.question = question
        self.answer = answer
        self.relatedNoteIDs = relatedNoteIDs
        self.answeredAt = answeredAt
    }
}
