import Foundation
import SwiftData

@Model
public final class LocalInsightSnapshot {
    #Unique<LocalInsightSnapshot>([\.id])
    #Index<LocalInsightSnapshot>([\.periodRaw, \.updatedAt], [\.deletedAt])

    public var id: String
    public var periodRaw: String
    public var statusRaw: String
    public var keyInsight: String?
    public var generatedAt: Date?
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        period: InsightsPeriodValue,
        status: InsightSnapshotStatusValue,
        keyInsight: String? = nil,
        generatedAt: Date? = nil,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.periodRaw = period.rawValue
        self.statusRaw = status.rawValue
        self.keyInsight = keyInsight
        self.generatedAt = generatedAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var period: InsightsPeriodValue {
        get { InsightsPeriodValue(rawValue: periodRaw) ?? .unspecified }
        set { periodRaw = newValue.rawValue }
    }

    public var status: InsightSnapshotStatusValue {
        get { InsightSnapshotStatusValue(rawValue: statusRaw) ?? .unspecified }
        set { statusRaw = newValue.rawValue }
    }
}
