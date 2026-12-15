import Foundation
import OSLog
import RevenueCat

actor RevenueCatStoreClient: BillingStoreClientProtocol {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "RevenueCatStoreClient"
    )

    private let apiKey: String
    private let entitlementLookupKey: String
    private var expectedUserID: String?
    private var packagesByProductID: [String: Package] = [:]
    private var productsByID: [String: StoreProduct] = [:]

    init(apiKey: String, entitlementLookupKey: String) {
        self.apiKey = apiKey
        self.entitlementLookupKey = entitlementLookupKey
    }

    func identify(userID: String) async {
        expectedUserID = userID
        ensureConfigured(initialAppUserID: userID)
        guard Purchases.shared.appUserID != userID else { return }

        do {
            _ = try await Purchases.shared.logIn(userID)
        } catch {
            Self.logger.error("RevenueCat logIn failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    func resetIdentity() async {
        expectedUserID = nil
        guard Purchases.isConfigured, !Purchases.shared.isAnonymous else { return }
        do {
            _ = try await Purchases.shared.logOut()
        } catch {
            Self.logger.error("RevenueCat logOut failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    func loadPlans() async throws -> [SubscriptionPlan] {
        ensureConfigured(initialAppUserID: expectedUserID)
        if let expectedUserID, !expectedUserID.isEmpty, Purchases.shared.appUserID != expectedUserID {
            _ = try? await Purchases.shared.logIn(expectedUserID)
        }

        packagesByProductID.removeAll()
        productsByID.removeAll()

        var rawItems: [(product: StoreProduct, packageType: PackageType?)] = []
        if let offerings = try? await Purchases.shared.offerings(),
            let currentOffering = offerings.current
        {
            for package in currentOffering.availablePackages {
                let product = package.storeProduct
                packagesByProductID[product.productIdentifier] = package
                productsByID[product.productIdentifier] = product
                rawItems.append((product, package.packageType))
            }
        }

        let missingIDs = SubscriptionProductCatalog.missingProductIDs(from: Set(productsByID.keys))
        if !missingIDs.isEmpty {
            let directProducts = await Purchases.shared.products(missingIDs)
            for product in directProducts where productsByID[product.productIdentifier] == nil {
                productsByID[product.productIdentifier] = product
                rawItems.append((product, nil))
            }
        }

        let productIDs = rawItems.map { $0.product.productIdentifier }
        let introEligibility =
            productIDs.isEmpty
            ? [:]
            : await Purchases.shared.checkTrialOrIntroDiscountEligibility(productIdentifiers: productIDs)

        let plans = rawItems.map { item in
            let isEligibleForIntro = introEligibility[item.product.productIdentifier]?.status.isEligible ?? false
            return mapProduct(
                item.product,
                packageType: item.packageType,
                isEligibleForIntro: isEligibleForIntro
            )
        }

        return SubscriptionProductCatalog.applyAnnualSavingsBadges(to: plans)
    }

    func purchase(productID: String) async throws -> BillingPurchaseOutcome {
        try await ensureIdentifiedForTransaction()

        do {
            if let package = packagesByProductID[productID] {
                let result = try await Purchases.shared.purchase(package: package)
                return result.userCancelled ? .cancelled : .purchased
            }

            let product: StoreProduct
            if let cached = productsByID[productID] {
                product = cached
            } else if let fetched = await Purchases.shared.products([productID]).first {
                productsByID[productID] = fetched
                product = fetched
            } else {
                throw BillingError.productUnavailable
            }

            let result = try await Purchases.shared.purchase(product: product)
            return result.userCancelled ? .cancelled : .purchased
        } catch let error as BillingError {
            throw error
        } catch {
            switch resolveErrorCode(error) {
            case .purchaseCancelledError:
                return .cancelled
            case .paymentPendingError:
                return .pending
            default:
                throw BillingError.purchaseFailed(error.localizedDescription)
            }
        }
    }

    func restorePurchases() async throws -> Bool {
        try await ensureIdentifiedForTransaction()
        do {
            let info = try await Purchases.shared.restorePurchases()
            if info.entitlements[entitlementLookupKey]?.isActive == true {
                return true
            }
            return !info.entitlements.active.isEmpty
        } catch {
            throw BillingError.restoreFailed(error.localizedDescription)
        }
    }

    func syncAfterOfferCodeRedemption() async throws -> Bool {
        try await ensureIdentifiedForTransaction()
        let info = try await Purchases.shared.syncPurchases()
        if info.entitlements[entitlementLookupKey]?.isActive == true {
            return true
        }
        return !info.entitlements.active.isEmpty
    }

    nonisolated func observeEntitlementUpdates(onUpdate: @escaping @Sendable () async -> Bool) -> Task<Void, Never> {
        Task { [self] in
            guard Purchases.isConfigured else { return }
            let lookupKey = self.entitlementLookupKey
            var lastSnapshot: (isActive: Bool, expirationDate: Date?)?

            for await customerInfo in Purchases.shared.customerInfoStream {
                guard !Task.isCancelled else { break }
                let activeUserID = await self.expectedUserID
                guard let activeUserID, !activeUserID.isEmpty, Purchases.shared.appUserID == activeUserID else {
                    continue
                }

                let entitlement = customerInfo.entitlements[lookupKey]
                let current = (
                    isActive: entitlement?.isActive ?? !customerInfo.entitlements.active.isEmpty,
                    expirationDate: entitlement?.expirationDate
                )
                if let previous = lastSnapshot {
                    if previous.isActive != current.isActive || previous.expirationDate != current.expirationDate {
                        if await onUpdate() {
                            lastSnapshot = current
                        }
                    }
                } else {
                    lastSnapshot = current
                }
            }
        }
    }

    private func ensureIdentifiedForTransaction() async throws {
        guard let expectedUserID, !expectedUserID.isEmpty else {
            throw BillingError.purchaseFailed("Sign in again to complete your subscription.")
        }
        ensureConfigured(initialAppUserID: expectedUserID)
        if Purchases.shared.appUserID != expectedUserID {
            do {
                _ = try await Purchases.shared.logIn(expectedUserID)
            } catch {
                Self.logger.error(
                    "RevenueCat identity verification failed: \(error.localizedDescription, privacy: .private)")
                throw BillingError.purchaseFailed(
                    "Could not verify your account with the subscription service. Try again.")
            }
        }
    }

    private func ensureConfigured(initialAppUserID: String? = nil) {
        guard !Purchases.isConfigured else { return }
        #if DEBUG
            Purchases.logLevel = .info
        #else
            Purchases.logLevel = .warn
        #endif

        var builder = Configuration.builder(withAPIKey: apiKey)
        if let initialAppUserID, !initialAppUserID.isEmpty {
            builder = builder.with(appUserID: initialAppUserID)
        }
        Purchases.configure(with: builder.build())
    }

    private func resolveErrorCode(_ error: Error) -> ErrorCode? {
        if let direct = error as? ErrorCode {
            return direct
        }
        return (error as NSError).asErrorCode
    }

    private func mapProduct(
        _ product: StoreProduct,
        packageType: PackageType?,
        isEligibleForIntro: Bool
    ) -> SubscriptionPlan {
        let period: SubscriptionPlanPeriod
        switch packageType {
        case .annual:
            period = .annual
        case .monthly:
            period = .monthly
        default:
            if let subPeriod = product.subscriptionPeriod {
                period = subPeriod.unit == .year ? .annual : .monthly
            } else {
                period = SubscriptionProductCatalog.period(for: product.productIdentifier)
            }
        }

        let introText: String?
        if isEligibleForIntro,
            let discount = product.introductoryDiscount,
            discount.paymentMode == .freeTrial
        {
            let unit: SubscriptionTrialUnit
            switch discount.subscriptionPeriod.unit {
            case .day: unit = .day
            case .week: unit = .week
            case .month: unit = .month
            case .year: unit = .year
            @unknown default: unit = .day
            }
            introText = SubscriptionProductCatalog.trialDurationText(
                unit: unit, value: discount.subscriptionPeriod.value)
        } else {
            introText = nil
        }

        return SubscriptionPlan(
            productID: product.productIdentifier,
            period: period,
            title: period.displayTitle,
            localizedPrice: product.localizedPriceString,
            decimalPrice: product.price,
            introductoryOfferText: introText
        )
    }
}
