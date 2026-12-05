import Foundation
import SwiftData

@Model
public final class LocalReflection {
    #Unique<LocalReflection>([\.id])
    #Index<LocalReflection>([\.userBookID, \.version], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var version: Int
    public var statusRaw: String
    public var whatStayed: String?
    public var whereStuck: String?
    public var ahaMoments: String?
    public var personalConnections: String?
    public var summaryShort: String?
    public var sourceNotesWatermark: Int64
    public var generatedAt: Date?
    public var stale: Bool
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        version: Int = 1,
        status: ReflectionStatusValue = .queued,
        whatStayed: String? = nil,
        whereStuck: String? = nil,
        ahaMoments: String? = nil,
        personalConnections: String? = nil,
        summaryShort: String? = nil,
        sourceNotesWatermark: Int64 = 0,
        generatedAt: Date? = nil,
        stale: Bool = false,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.version = version
        self.statusRaw = status.rawValue
        self.whatStayed = whatStayed
        self.whereStuck = whereStuck
        self.ahaMoments = ahaMoments
        self.personalConnections = personalConnections
        self.summaryShort = summaryShort
        self.sourceNotesWatermark = sourceNotesWatermark
        self.generatedAt = generatedAt
        self.stale = stale
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var status: ReflectionStatusValue {
        get { ReflectionStatusValue(rawValue: statusRaw) ?? .unspecified }
        set { statusRaw = newValue.rawValue }
    }
}
