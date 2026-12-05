import Foundation
import SwiftData

@Model
public final class LocalEntitlement {
    #Unique<LocalEntitlement>([\.singletonKey])

    public var singletonKey: String
    public var tierRaw: String
    public var statusRaw: String
    public var expiresAt: Date?
    public var willRenew: Bool
    public var updatedAt: Date

    public init(
        singletonKey: String = "current",
        tier: SubscriptionTier = .free,
        status: EntitlementStatus = .active,
        expiresAt: Date? = nil,
        willRenew: Bool = false,
        updatedAt: Date = .distantPast
    ) {
        self.singletonKey = singletonKey
        self.tierRaw = tier.rawValue
        self.statusRaw = status.rawValue
        self.expiresAt = expiresAt
        self.willRenew = willRenew
        self.updatedAt = updatedAt
    }

    public var tier: SubscriptionTier {
        get { SubscriptionTier(rawValue: tierRaw) ?? .unspecified }
        set { tierRaw = newValue.rawValue }
    }

    public var status: EntitlementStatus {
        get { EntitlementStatus(rawValue: statusRaw) ?? .unspecified }
        set { statusRaw = newValue.rawValue }
    }

    public var entitlementInfo: EntitlementInfo {
        EntitlementInfo(
            tier: tier,
            status: status,
            expiresAt: expiresAt,
            willRenew: willRenew,
            updatedAt: updatedAt
        )
    }

    public func isActivePro(at now: Date) -> Bool {
        entitlementInfo.isActivePro(at: now)
    }
}
