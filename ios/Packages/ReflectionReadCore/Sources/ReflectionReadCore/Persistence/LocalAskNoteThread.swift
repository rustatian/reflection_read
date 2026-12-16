import Foundation
import SwiftData

/// Persisted per-book Ask My Notes conversation thread synced via E2EE records.
@Model
public final class LocalAskNoteThread {
    #Unique<LocalAskNoteThread>([\.id])
    #Index<LocalAskNoteThread>([\.userBookID, \.updatedAt], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        title: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }
}
