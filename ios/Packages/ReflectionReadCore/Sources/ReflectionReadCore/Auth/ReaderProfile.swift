import Foundation

public struct ReaderProfile: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let roleHeadline: String?
    public let bio: String?
    public let avatarURL: URL?
    public let focusSkills: [UserSkillInfo]
    public let aiConsentAt: Date?
    public let entitlement: EntitlementInfo
    public let quota: QuotaInfo
    public let updatedAt: Date

    public init(
        id: String,
        displayName: String,
        roleHeadline: String? = nil,
        bio: String? = nil,
        avatarURL: URL? = nil,
        focusSkills: [UserSkillInfo] = [],
        aiConsentAt: Date? = nil,
        entitlement: EntitlementInfo = EntitlementInfo(tier: .free, status: .active),
        quota: QuotaInfo = QuotaInfo(),
        updatedAt: Date = .distantPast
    ) {
        self.id = id
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.avatarURL = avatarURL
        self.focusSkills = focusSkills
        self.aiConsentAt = aiConsentAt
        self.entitlement = entitlement
        self.quota = quota
        self.updatedAt = updatedAt
    }

    public var hasAIConsent: Bool {
        aiConsentAt != nil
    }
}
