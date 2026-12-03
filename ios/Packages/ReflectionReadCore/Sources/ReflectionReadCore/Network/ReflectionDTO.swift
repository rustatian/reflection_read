import Foundation

public struct ReflectionDTO: Sendable, Equatable, Identifiable {
    public let id: String
    public let userBookID: String
    public let version: Int
    public let status: ReflectionStatusValue
    public let whatStayed: String?
    public let whereStuck: String?
    public let ahaMoments: String?
    public let personalConnections: String?
    public let summaryShort: String?
    public let sourceNotesWatermark: Int64
    public let generatedAt: Date?
    public let stale: Bool
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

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
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.version = version
        self.status = status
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
    }
}
