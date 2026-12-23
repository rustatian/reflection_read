import Foundation

public struct StatelessReflectAnswerInput: Sendable, Equatable {
    public let id: String
    public let question: String
    public let answer: String
    public let answeredAt: Date?

    public init(
        id: String,
        question: String,
        answer: String,
        answeredAt: Date? = nil
    ) {
        self.id = id
        self.question = question
        self.answer = answer
        self.answeredAt = answeredAt
    }
}
