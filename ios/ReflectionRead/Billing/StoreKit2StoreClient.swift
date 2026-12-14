import Foundation
import StoreKit
import UIKit

actor StoreKit2StoreClient: BillingStoreClientProtocol {
    private var appAccountToken: UUID?
    private var cachedProductsByID: [String: Product] = [:]

    func identify(userID: String) async {
        appAccountToken = UUID(uuidString: userID)
    }

    func resetIdentity() async {
        appAccountToken = nil
    }

    func loadPlans() async throws -> [SubscriptionPlan] {
        let products = try await Product.products(for: SubscriptionProductCatalog.allProductIDs)
        var loaded: [SubscriptionPlan] = []
        cachedProductsByID = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })

        for product in products {
            let period = resolvePeriod(for: product)
            let introText = await introductoryOfferText(for: product)
            loaded.append(
                SubscriptionPlan(
                    productID: product.id,
                    period: period,
                    title: product.displayName.isEmpty ? period.displayTitle : product.displayName,
                    localizedPrice: product.displayPrice,
                    decimalPrice: product.price,
                    introductoryOfferText: introText
                )
            )
        }

        return SubscriptionProductCatalog.applyAnnualSavingsBadges(to: loaded)
    }

    func purchase(productID: String) async throws -> BillingPurchaseOutcome {
        let product: Product
        if let cached = cachedProductsByID[productID] {
            product = cached
        } else if let fetched = try await Product.products(for: [productID]).first {
            cachedProductsByID[productID] = fetched
            product = fetched
        } else {
            throw BillingError.productUnavailable
        }

        var options: Set<Product.PurchaseOption> = []
        if let appAccountToken {
            options.insert(.appAccountToken(appAccountToken))
        }

        let result = try await performPurchase(product: product, options: options)
        switch result {
        case let .success(.verified(transaction)):
            return .purchased(finishTransaction: {
                await transaction.finish()
            })
        case .success(.unverified):
            throw BillingError.verificationFailed
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    func restorePurchases() async throws -> Bool {
        try await AppStore.sync()
        return await hasActiveLocalProEntitlement()
    }

    func syncAfterOfferCodeRedemption() async throws -> Bool {
        await hasActiveLocalProEntitlement()
    }

    nonisolated func observeEntitlementUpdates(onUpdate: @escaping @Sendable () async -> Bool) -> Task<Void, Never> {
        Task {
            for await verification in Transaction.updates {
                guard !Task.isCancelled else { break }
                guard case let .verified(transaction) = verification else { continue }
                guard SubscriptionProductCatalog.allProductIDs.contains(transaction.productID) else { continue }
                if await onUpdate() {
                    await transaction.finish()
                }
            }
        }
    }

    func hasActiveLocalProEntitlement(now: Date = Date()) async -> Bool {
        for await verification in Transaction.currentEntitlements {
            guard case let .verified(transaction) = verification else { continue }
            guard SubscriptionProductCatalog.allProductIDs.contains(transaction.productID) else { continue }
            guard transaction.revocationDate == nil else { continue }
            if let expirationDate = transaction.expirationDate, expirationDate <= now {
                continue
            }
            return true
        }
        return false
    }

    @MainActor
    private func performPurchase(
        product: Product,
        options: Set<Product.PurchaseOption>
    ) async throws -> Product.PurchaseResult {
        let scene =
            UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        if let scene {
            return try await product.purchase(confirmIn: scene, options: options)
        }
        return try await product.purchase(options: options)
    }

    private func resolvePeriod(for product: Product) -> SubscriptionPlanPeriod {
        if let unit = product.subscription?.subscriptionPeriod.unit {
            return unit == .year ? .annual : .monthly
        }
        return SubscriptionProductCatalog.period(for: product.id)
    }

    private func introductoryOfferText(for product: Product) async -> String? {
        guard let subscription = product.subscription,
            let offer = subscription.introductoryOffer,
            offer.paymentMode == .freeTrial
        else {
            return nil
        }

        let eligible = await subscription.isEligibleForIntroOffer
        guard eligible else { return nil }

        let mappedUnit: SubscriptionTrialUnit
        switch offer.period.unit {
        case .day: mappedUnit = .day
        case .week: mappedUnit = .week
        case .month: mappedUnit = .month
        case .year: mappedUnit = .year
        @unknown default: mappedUnit = .day
        }
        return SubscriptionProductCatalog.trialDurationText(unit: mappedUnit, value: offer.period.value)
    }
}
