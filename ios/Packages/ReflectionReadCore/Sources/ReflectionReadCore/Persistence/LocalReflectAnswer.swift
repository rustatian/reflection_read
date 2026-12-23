import Foundation
import SwiftData

@Model
public final class LocalReflectAnswer {
    #Unique<LocalReflectAnswer>([\.id])
    #Index<LocalReflectAnswer>([\.userBookID, \.answeredAt], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var question: String
    public var answer: String
    public var relatedNoteIDs: [String]
    public var answeredAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        question: String,
        answer: String,
        relatedNoteIDs: [String] = [],
        answeredAt: Date = .now,
        updatedAt: Date = .now,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.question = question
        self.answer = answer
        self.relatedNoteIDs = relatedNoteIDs
        self.answeredAt = answeredAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }
}
