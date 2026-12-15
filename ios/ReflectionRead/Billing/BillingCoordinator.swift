import Foundation
import Observation
import OSLog
import ReflectionReadCore
import StoreKit

@MainActor
@Observable
final class BillingCoordinator {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "BillingCoordinator"
    )

    private(set) var plans: [SubscriptionPlan]
    var selectedProductID: String
    private(set) var isLoadingPlans = false
    private(set) var isPurchasing = false
    private(set) var isRestoring = false
    private(set) var isRedeemingOfferCode = false
    var isPaywallPresented: Bool
    private(set) var paywallTriggerMessage: String?
    private(set) var errorMessage: String?
    private(set) var statusMessage: String?

    private let storeClient: any BillingStoreClientProtocol
    private let syncBillingHandler: @MainActor () async throws(APIError) -> BillingSyncResult
    private let onBillingSynced: @MainActor (BillingSyncResult) -> Void
    private let observeEntitlementUpdates: Bool
    private var preserveStatusOnPaywallDismiss = false
    private var pendingIdentityTask: Task<Void, Never>?
    private var entitlementUpdatesTask: Task<Void, Never>?

    init(
        storeClient: any BillingStoreClientProtocol,
        syncBillingHandler: @escaping @MainActor () async throws(APIError) -> BillingSyncResult,
        onBillingSynced: @escaping @MainActor (BillingSyncResult) -> Void,
        observeEntitlementUpdates: Bool = false,
        initialPlans: [SubscriptionPlan] = [],
        isPaywallPresented: Bool = false
    ) {
        self.storeClient = storeClient
        self.syncBillingHandler = syncBillingHandler
        self.onBillingSynced = onBillingSynced
        self.observeEntitlementUpdates = observeEntitlementUpdates
        self.plans = initialPlans
        self.selectedProductID = initialPlans.first?.productID ?? SubscriptionProductCatalog.annualProductID
        self.isPaywallPresented = isPaywallPresented
    }

    isolated deinit {
        entitlementUpdatesTask?.cancel()
        pendingIdentityTask?.cancel()
    }

    var selectedPlan: SubscriptionPlan? {
        plans.first(where: { $0.productID == selectedProductID }) ?? plans.first
    }

    func identifyUser(userID: String) async {
        let previous = pendingIdentityTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.storeClient.identify(userID: userID)
            if self.observeEntitlementUpdates && self.entitlementUpdatesTask == nil {
                self.startEntitlementUpdatesListener()
            }
        }
        pendingIdentityTask = task
        await task.value
    }

    func resetUser() async {
        entitlementUpdatesTask?.cancel()
        entitlementUpdatesTask = nil
        isPaywallPresented = false
        preserveStatusOnPaywallDismiss = false
        paywallTriggerMessage = nil
        errorMessage = nil
        statusMessage = nil

        let previous = pendingIdentityTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.storeClient.resetIdentity()
        }
        pendingIdentityTask = task
        await task.value
    }

    func presentPaywall(reason: String? = nil) {
        preserveStatusOnPaywallDismiss = false
        errorMessage = nil
        statusMessage = nil
        paywallTriggerMessage = reason
        isPaywallPresented = true
    }

    func handlePaywallDismissed() {
        paywallTriggerMessage = nil
        errorMessage = nil
        if !preserveStatusOnPaywallDismiss {
            statusMessage = nil
        }
        preserveStatusOnPaywallDismiss = false
    }

    func clearError() {
        errorMessage = nil
    }

    func loadPlans(force: Bool = false) async {
        await pendingIdentityTask?.value
        if !force && !plans.isEmpty {
            return
        }
        guard !isLoadingPlans else { return }
        isLoadingPlans = true
        errorMessage = nil
        defer { isLoadingPlans = false }

        do {
            let loaded = try await storeClient.loadPlans()
            plans = loaded
            if !loaded.contains(where: { $0.productID == selectedProductID }), let first = loaded.first {
                selectedProductID = first.productID
            }
            if loaded.isEmpty {
                errorMessage = BillingError.productUnavailable.localizedDescription
            }
        } catch {
            if !Task.isCancelled {
                Self.logger.error("Failed to load subscription plans: \(error.localizedDescription, privacy: .private)")
                errorMessage = AppErrorMapper.message(for: error, context: .billing)
            }
        }
    }

    func purchaseSelectedPlan() async {
        await pendingIdentityTask?.value
        guard !isPurchasing, !isRestoring, !isRedeemingOfferCode else { return }
        guard let plan = selectedPlan else {
            errorMessage = BillingError.productUnavailable.localizedDescription
            return
        }

        preserveStatusOnPaywallDismiss = false
        errorMessage = nil
        statusMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }

        let outcome: BillingPurchaseOutcome
        do {
            outcome = try await storeClient.purchase(productID: plan.productID)
        } catch {
            if !Task.isCancelled {
                Self.logger.error("Purchase failed: \(error.localizedDescription, privacy: .private)")
                errorMessage = AppErrorMapper.message(for: error, context: .billing)
            }
            return
        }

        switch outcome {
        case .cancelled:
            return
        case .pending:
            statusMessage = "Your purchase is pending approval."
            return
        case let .purchased(finishTransaction):
            do {
                let synced = try await syncBillingHandler()
                onBillingSynced(synced)
                await finishTransaction?()
                completeProActivationSync(statusMessage: "Reflection Read Pro is now active.")
            } catch .cancelled {
                return
            } catch {
                Self.logger.error(
                    "Billing sync after purchase failed: \(error.localizedDescription, privacy: .private)")
                errorMessage =
                    "Purchase confirmed by Apple. Could not sync your Pro status right now; tap Restore purchases in a moment."
            }
        }
    }

    func restorePurchases() async {
        await pendingIdentityTask?.value
        guard !isPurchasing, !isRestoring, !isRedeemingOfferCode else { return }

        preserveStatusOnPaywallDismiss = false
        errorMessage = nil
        statusMessage = nil
        isRestoring = true
        defer { isRestoring = false }

        let foundLocalEntitlement: Bool
        do {
            foundLocalEntitlement = try await storeClient.restorePurchases()
        } catch {
            if !Task.isCancelled {
                Self.logger.error("Restore purchases failed: \(error.localizedDescription, privacy: .private)")
                errorMessage = AppErrorMapper.message(for: error, context: .billing)
            }
            return
        }

        do {
            let synced = try await syncBillingHandler()
            onBillingSynced(synced)
            if synced.entitlement.isActivePro(at: Date()) {
                completeProActivationSync(statusMessage: "Your Reflection Read Pro subscription is active.")
            } else if foundLocalEntitlement {
                statusMessage =
                    "Your App Store subscription is active on this device. Pro limits update once server sync completes."
            } else {
                statusMessage = "No active Pro subscription was found for this Apple Account."
            }
        } catch .cancelled {
            return
        } catch {
            Self.logger.error("Billing sync after restore failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .billing)
        }
    }

    func handleOfferCodeRedemption(_ result: Result<VerificationResult<Transaction>, any Error>) async {
        await pendingIdentityTask?.value
        guard !isPurchasing, !isRestoring, !isRedeemingOfferCode else { return }

        preserveStatusOnPaywallDismiss = false
        errorMessage = nil
        statusMessage = nil
        isRedeemingOfferCode = true
        defer { isRedeemingOfferCode = false }

        switch result {
        case let .failure(error):
            if case StoreKitError.userCancelled = error {
                return
            }
            if error is CancellationError {
                return
            }
            Self.logger.error("Offer code redemption failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .billing)

        case .success(.unverified):
            errorMessage = BillingError.verificationFailed.localizedDescription

        case let .success(.verified(transaction)):
            let foundLocal: Bool
            do {
                foundLocal = try await storeClient.syncAfterOfferCodeRedemption()
            } catch {
                if !Task.isCancelled {
                    Self.logger.error(
                        "Store sync after offer code failed: \(error.localizedDescription, privacy: .private)")
                    errorMessage =
                        "Offer code redeemed with Apple. Could not sync your Pro status right now; tap Restore purchases in a moment."
                }
                return
            }

            do {
                let synced = try await syncBillingHandler()
                onBillingSynced(synced)
                await transaction.finish()
                if synced.entitlement.isActivePro(at: Date()) {
                    completeProActivationSync(statusMessage: "Offer code applied. Reflection Read Pro is now active.")
                } else if foundLocal {
                    statusMessage = "Offer code redeemed with Apple. Pro limits update once server sync completes."
                } else {
                    statusMessage = "Offer code processed."
                }
            } catch .cancelled {
                return
            } catch {
                if !Task.isCancelled {
                    Self.logger.error(
                        "Billing sync after offer code failed: \(error.localizedDescription, privacy: .private)")
                    errorMessage =
                        "Offer code redeemed with Apple. Could not sync your Pro status right now; tap Restore purchases in a moment."
                }
            }
        }
    }

    private func completeProActivationSync(statusMessage: String) {
        preserveStatusOnPaywallDismiss = isPaywallPresented
        isPaywallPresented = false
        paywallTriggerMessage = nil
        self.statusMessage = statusMessage
    }

    private func startEntitlementUpdatesListener() {
        entitlementUpdatesTask = storeClient.observeEntitlementUpdates { [weak self] in
            guard let self else { return false }
            return await self.syncFromEntitlementUpdate()
        }
    }

    private func syncFromEntitlementUpdate() async -> Bool {
        do {
            let synced = try await syncBillingHandler()
            onBillingSynced(synced)
            return true
        } catch {
            return false
        }
    }

    #if DEBUG
        static func makePreview(isPaywallPresented: Bool = false) -> BillingCoordinator {
            let previewPlans = SubscriptionProductCatalog.applyAnnualSavingsBadges(to: [
                SubscriptionPlan(
                    productID: SubscriptionProductCatalog.annualProductID,
                    period: .annual,
                    title: "Pro Annual",
                    localizedPrice: "$24.99",
                    decimalPrice: Decimal(string: "24.99") ?? 24.99,
                    introductoryOfferText: "7-day free trial"
                ),
                SubscriptionPlan(
                    productID: SubscriptionProductCatalog.monthlyProductID,
                    period: .monthly,
                    title: "Pro Monthly",
                    localizedPrice: "$2.99",
                    decimalPrice: Decimal(string: "2.99") ?? 2.99,
                    introductoryOfferText: "7-day free trial"
                ),
            ])
            return BillingCoordinator(
                storeClient: PreviewBillingStoreClient(plans: previewPlans),
                syncBillingHandler: {
                    BillingSyncResult(
                        entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                        quota: QuotaInfo(
                            voiceMinutesUsed: 3.5,
                            voiceMinutesLimit: 120,
                            reflectionsUsed: 1,
                            reflectionsLimit: 30,
                            insightsUsed: 1,
                            insightsLimit: 30
                        )
                    )
                },
                onBillingSynced: { _ in },
                observeEntitlementUpdates: false,
                initialPlans: previewPlans,
                isPaywallPresented: isPaywallPresented
            )
        }
    #endif
}

#if DEBUG
    private struct PreviewBillingStoreClient: BillingStoreClientProtocol {
        let plans: [SubscriptionPlan]
        func identify(userID: String) async {}
        func resetIdentity() async {}
        func loadPlans() async throws -> [SubscriptionPlan] { plans }
        func purchase(productID: String) async throws -> BillingPurchaseOutcome { .purchased }
        func restorePurchases() async throws -> Bool { true }
    }
#endif
