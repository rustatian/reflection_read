import Foundation

public struct UserSkillInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        id: String,
        name: String,
        updatedAt: Date,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}
