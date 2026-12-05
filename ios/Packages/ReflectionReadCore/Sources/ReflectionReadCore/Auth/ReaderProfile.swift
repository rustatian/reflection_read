import Foundation

public struct ReaderProfile: Sendable, Equatable, Identifiable {
    public let id: String
    public let aiConsentAt: Date?
    public let entitlement: EntitlementInfo
    public let quota: QuotaInfo
    public let updatedAt: Date

    public init(
        id: String,
        aiConsentAt: Date? = nil,
        entitlement: EntitlementInfo = EntitlementInfo(tier: .free, status: .active),
        quota: QuotaInfo = QuotaInfo(),
        updatedAt: Date = .distantPast
    ) {
        self.id = id
        self.aiConsentAt = aiConsentAt
        self.entitlement = entitlement
        self.quota = quota
        self.updatedAt = updatedAt
    }

    public var hasAIConsent: Bool {
        aiConsentAt != nil
    }
}
