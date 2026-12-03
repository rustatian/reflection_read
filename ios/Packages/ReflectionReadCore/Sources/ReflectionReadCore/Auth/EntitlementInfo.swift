import Foundation

public struct EntitlementInfo: Sendable, Equatable {
    public let tier: SubscriptionTier
    public let status: EntitlementStatus
    public let expiresAt: Date?
    public let willRenew: Bool
    public let updatedAt: Date

    public init(
        tier: SubscriptionTier,
        status: EntitlementStatus,
        expiresAt: Date? = nil,
        willRenew: Bool = false,
        updatedAt: Date = .distantPast
    ) {
        self.tier = tier
        self.status = status
        self.expiresAt = expiresAt
        self.willRenew = willRenew
        self.updatedAt = updatedAt
    }

    public func isActivePro(at now: Date) -> Bool {
        guard tier == .pro else { return false }
        guard status == .active || status == .gracePeriod else { return false }
        if let expiresAt, expiresAt <= now {
            return false
        }
        return true
    }
}
