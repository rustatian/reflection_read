import Foundation

public struct SaveAskBookNotesExchangeMutation: Sendable, Equatable {
    public let userBookID: String
    public let threadID: String
    public let adoptLegacyMessages: Bool
    public let initialThreadTitle: String?
    public let questionMessageID: String
    public let question: String
    public let questionCreatedAt: Date
    public let answerMessageID: String
    public let result: AskBookNotesResult
    public let answerCreatedAt: Date?

    public init(
        userBookID: String,
        threadID: String = UUIDv7.generate(),
        adoptLegacyMessages: Bool = false,
        initialThreadTitle: String? = nil,
        questionMessageID: String = UUIDv7.generate(),
        question: String,
        questionCreatedAt: Date = Date(),
        answerMessageID: String = UUIDv7.generate(),
        result: AskBookNotesResult,
        answerCreatedAt: Date? = nil
    ) {
        self.userBookID = userBookID
        self.threadID = threadID
        self.adoptLegacyMessages = adoptLegacyMessages
        self.initialThreadTitle = initialThreadTitle
        self.questionMessageID = questionMessageID
        self.question = question
        self.questionCreatedAt = questionCreatedAt
        self.answerMessageID = answerMessageID
        self.result = result
        self.answerCreatedAt = answerCreatedAt
    }
}

public struct SavedAskBookNotesExchange: Sendable, Equatable {
    public let userBookID: String
    public let threadID: String
    public let threadTitle: String
    public let questionMessageID: String
    public let question: String
    public let questionCreatedAt: Date
    public let answerMessageID: String
    public let result: AskBookNotesResult
    public let answerCreatedAt: Date

    public init(
        userBookID: String,
        threadID: String,
        threadTitle: String,
        questionMessageID: String,
        question: String,
        questionCreatedAt: Date,
        answerMessageID: String,
        result: AskBookNotesResult,
        answerCreatedAt: Date
    ) {
        self.userBookID = userBookID
        self.threadID = threadID
        self.threadTitle = threadTitle
        self.questionMessageID = questionMessageID
        self.question = question
        self.questionCreatedAt = questionCreatedAt
        self.answerMessageID = answerMessageID
        self.result = result
        self.answerCreatedAt = answerCreatedAt
    }
}
