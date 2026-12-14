import Foundation

enum BillingPurchaseOutcome: Sendable {
    case purchased(finishTransaction: (@Sendable () async -> Void)?)
    case pending
    case cancelled

    static var purchased: Self {
        .purchased(finishTransaction: nil)
    }
}

enum BillingError: Error, Sendable, Equatable, LocalizedError {
    case productUnavailable
    case verificationFailed
    case purchaseFailed(String)
    case restoreFailed(String)

    var errorDescription: String? {
        switch self {
        case .productUnavailable:
            "Subscription plans are not available from the App Store right now."
        case .verificationFailed:
            "Could not verify the App Store transaction."
        case let .purchaseFailed(message):
            message
        case let .restoreFailed(message):
            message
        }
    }
}

protocol BillingStoreClientProtocol: Sendable {
    func identify(userID: String) async
    func resetIdentity() async
    func loadPlans() async throws -> [SubscriptionPlan]
    func purchase(productID: String) async throws -> BillingPurchaseOutcome
    func restorePurchases() async throws -> Bool
    func syncAfterOfferCodeRedemption() async throws -> Bool
    func observeEntitlementUpdates(onUpdate: @escaping @Sendable () async -> Bool) -> Task<Void, Never>
}

extension BillingStoreClientProtocol {
    func syncAfterOfferCodeRedemption() async throws -> Bool {
        false
    }

    func observeEntitlementUpdates(onUpdate: @escaping @Sendable () async -> Bool) -> Task<Void, Never> {
        Task {}
    }
}
