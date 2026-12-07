import Foundation
import SwiftData

@Model
public final class LocalQuote {
    #Unique<LocalQuote>([\.id])
    #Index<LocalQuote>([\.userBookID, \.createdAt], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var text: String
    public var location: String?
    public var note: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        text: String,
        location: String? = nil,
        note: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.text = text
        self.location = location
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }
}
