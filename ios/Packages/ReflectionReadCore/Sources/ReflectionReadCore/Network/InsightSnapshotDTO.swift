import Foundation

public struct InsightSnapshotDTO: Sendable, Equatable, Identifiable {
    public let id: String
    public let period: InsightsPeriodValue
    public let status: InsightSnapshotStatusValue
    public let keyInsight: String?
    public let generatedAt: Date?
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        id: String,
        period: InsightsPeriodValue,
        status: InsightSnapshotStatusValue,
        keyInsight: String? = nil,
        generatedAt: Date? = nil,
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.period = period
        self.status = status
        self.keyInsight = keyInsight
        self.generatedAt = generatedAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}
