import Foundation
import SwiftData

@Model
public final class LocalSkill {
    #Unique<LocalSkill>([\.id])
    #Index<LocalSkill>([\.deletedAt, \.name])

    public var id: String
    public var name: String
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        name: String,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }
}
