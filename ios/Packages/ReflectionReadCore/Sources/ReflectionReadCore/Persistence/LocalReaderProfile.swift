import Foundation
import SwiftData

@Model
public final class LocalReaderProfile {
    #Unique<LocalReaderProfile>([\.id])

    public var id: String
    public var displayName: String
    public var roleHeadline: String?
    public var bio: String?
    public var avatarURLString: String?
    public var focusSkillNames: [String]
    public var aiConsentAt: Date?
    public var voiceMinutesUsed: Double
    public var voiceMinutesLimit: Int
    public var reflectionsUsed: Int
    public var reflectionsLimit: Int
    public var periodResetsAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        displayName: String,
        roleHeadline: String? = nil,
        bio: String? = nil,
        avatarURLString: String? = nil,
        focusSkillNames: [String] = [],
        aiConsentAt: Date? = nil,
        voiceMinutesUsed: Double = 0,
        voiceMinutesLimit: Int = 10,
        reflectionsUsed: Int = 0,
        reflectionsLimit: Int = 2,
        periodResetsAt: Date = .distantFuture,
        updatedAt: Date = .distantPast
    ) {
        self.id = id
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.avatarURLString = avatarURLString
        self.focusSkillNames = focusSkillNames
        self.aiConsentAt = aiConsentAt
        self.voiceMinutesUsed = voiceMinutesUsed
        self.voiceMinutesLimit = voiceMinutesLimit
        self.reflectionsUsed = reflectionsUsed
        self.reflectionsLimit = reflectionsLimit
        self.periodResetsAt = periodResetsAt
        self.updatedAt = updatedAt
    }
}
