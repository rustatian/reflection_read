import Foundation
import SwiftData

@Model
public final class LocalReaderProfile {
    #Unique<LocalReaderProfile>([\.id])

    public var id: String
    public var displayName: String
    public var roleHeadline: String?
    public var bio: String?
    public var avatarBlobID: String? = nil
    public var avatarLocalPath: String? = nil
    public var focusSkillNames: [String]
    public var aiConsentAt: Date?
    public var voiceMinutesUsed: Double
    public var voiceMinutesLimit: Int
    public var reflectionsUsed: Int
    public var reflectionsLimit: Int
    public var insightsUsed: Int = 0
    public var insightsLimit: Int = 2
    public var periodResetsAt: Date
    public var updatedAt: Date
    public var syncSeq: Int64 = 0
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        displayName: String = "",
        roleHeadline: String? = nil,
        bio: String? = nil,
        avatarBlobID: String? = nil,
        avatarLocalPath: String? = nil,
        focusSkillNames: [String] = [],
        aiConsentAt: Date? = nil,
        voiceMinutesUsed: Double = 0,
        voiceMinutesLimit: Int = 5,
        reflectionsUsed: Int = 0,
        reflectionsLimit: Int = 2,
        insightsUsed: Int = 0,
        insightsLimit: Int = 2,
        periodResetsAt: Date = .distantFuture,
        updatedAt: Date = .distantPast,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.avatarBlobID = avatarBlobID
        self.avatarLocalPath = avatarLocalPath
        self.focusSkillNames = focusSkillNames
        self.aiConsentAt = aiConsentAt
        self.voiceMinutesUsed = voiceMinutesUsed
        self.voiceMinutesLimit = voiceMinutesLimit
        self.reflectionsUsed = reflectionsUsed
        self.reflectionsLimit = reflectionsLimit
        self.insightsUsed = insightsUsed
        self.insightsLimit = insightsLimit
        self.periodResetsAt = periodResetsAt
        self.updatedAt = updatedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }
}
