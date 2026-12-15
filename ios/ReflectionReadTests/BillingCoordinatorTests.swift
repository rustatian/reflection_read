import Foundation
import ObjectiveC
import ReflectionReadCore
import StoreKitTest
import SwiftData
import Synchronization
import Testing
@testable import ReflectionRead

@Suite(.serialized)
struct BillingCoordinatorTests {
    private struct SavingsCase: Sendable, CustomTestStringConvertible {
        let name: String
        let monthly: Decimal
        let annual: Decimal
        let expectedPercent: Int?

        var testDescription: String { name }
    }

    private struct TrialTextCase: Sendable, CustomTestStringConvertible {
        let name: String
        let unit: SubscriptionTrialUnit
        let value: Int
        let expected: String

        var testDescription: String { name }
    }

    private struct MissingProductsCase: Sendable, CustomTestStringConvertible {
        let name: String
        let loadedProductIDs: Set<String>
        let expectedMissing: [String]

        var testDescription: String { name }
    }

    private static let savingsCases: [SavingsCase] = [
        SavingsCase(
            name: "standard 2.99 monthly vs 24.99 annual saves 30 percent",
            monthly: Decimal(string: "2.99")!,
            annual: Decimal(string: "24.99")!,
            expectedPercent: 30
        ),
        SavingsCase(
            name: "10 monthly vs 96 annual saves 20 percent",
            monthly: 10,
            annual: 96,
            expectedPercent: 20
        ),
        SavingsCase(
            name: "no savings when annual equals 12 months",
            monthly: Decimal(string: "6.99")!,
            annual: Decimal(string: "83.88")!,
            expectedPercent: nil
        ),
        SavingsCase(
            name: "suppresses negligible savings under 5 percent",
            monthly: 10,
            annual: 117,
            expectedPercent: nil
        ),
        SavingsCase(
            name: "returns nil for zero monthly price",
            monthly: 0,
            annual: 49,
            expectedPercent: nil
        ),
    ]

    private static let trialCases: [TrialTextCase] = [
        TrialTextCase(
            name: "one week formats as 7-day free trial", unit: .week, value: 1, expected: "7-day free trial"),
        TrialTextCase(
            name: "three days formats as 3-day free trial", unit: .day, value: 3, expected: "3-day free trial"),
        TrialTextCase(
            name: "one month formats as singular 1-month free trial", unit: .month, value: 1,
            expected: "1-month free trial"),
        TrialTextCase(
            name: "two months formats as plural 2-month free trial", unit: .month, value: 2,
            expected: "2-month free trial"),
    ]

    private static let missingProductsCases: [MissingProductsCase] = [
        MissingProductsCase(
            name: "empty loaded set returns both annual and monthly",
            loadedProductIDs: [],
            expectedMissing: [SubscriptionProductCatalog.annualProductID, SubscriptionProductCatalog.monthlyProductID]
        ),
        MissingProductsCase(
            name: "monthly only returns missing annual",
            loadedProductIDs: [SubscriptionProductCatalog.monthlyProductID],
            expectedMissing: [SubscriptionProductCatalog.annualProductID]
        ),
        MissingProductsCase(
            name: "annual only returns missing monthly",
            loadedProductIDs: [SubscriptionProductCatalog.annualProductID],
            expectedMissing: [SubscriptionProductCatalog.monthlyProductID]
        ),
        MissingProductsCase(
            name: "both products loaded returns empty",
            loadedProductIDs: [
                SubscriptionProductCatalog.annualProductID, SubscriptionProductCatalog.monthlyProductID,
            ],
            expectedMissing: []
        ),
    ]

    @Test(arguments: savingsCases)
    private func calculatesAnnualSavingsPercent(_ testCase: SavingsCase) {
        let actual = SubscriptionProductCatalog.annualSavingsPercent(
            monthlyPrice: testCase.monthly,
            annualPrice: testCase.annual
        )
        #expect(actual == testCase.expectedPercent)
    }

    @Test(arguments: trialCases)
    private func formatsTrialDurationText(_ testCase: TrialTextCase) {
        let actual = SubscriptionProductCatalog.trialDurationText(
            unit: testCase.unit,
            value: testCase.value
        )
        #expect(actual == testCase.expected)
    }

    @Test(arguments: missingProductsCases)
    private func identifiesMissingCatalogProductIDs(_ testCase: MissingProductsCase) {
        let actual = SubscriptionProductCatalog.missingProductIDs(from: testCase.loadedProductIDs)
        #expect(actual == testCase.expectedMissing)
    }

    @Test
    @MainActor
    func identifyAndResetUserBindAndClearStoreIdentity() async {
        let storeClient = MockBillingStoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                BillingSyncResult(entitlement: EntitlementInfo(tier: .free, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )
        let userID = "01950000-0000-7000-8000-000000000777"

        await coordinator.identifyUser(userID: userID)
        #expect(await storeClient.identifiedUserIDs == [userID])

        coordinator.presentPaywall(reason: "Monthly limit reached.")
        #expect(coordinator.isPaywallPresented == true)

        await coordinator.resetUser()
        #expect(await storeClient.resetCount == 1)
        #expect(coordinator.isPaywallPresented == false)
        #expect(coordinator.paywallTriggerMessage == nil)
    }

    @Test
    @MainActor
    func purchaseTriggersSyncBillingUpdatesSessionStoreAndDismissesPaywall() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: "01950000-0000-7000-8000-000000000001", displayName: "Olga"))
        try seedContext.save()

        let syncBillingCallCount = Mutex(0)
        let apiClient = AppStubAPIClient(
            syncBillingHandler: {
                syncBillingCallCount.withLock { $0 += 1 }
                return BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(
                        voiceMinutesUsed: 3.5, voiceMinutesLimit: 120, reflectionsUsed: 1, reflectionsLimit: 30,
                        insightsUsed: 1, insightsLimit: 30)
                )
            }
        )
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "billing-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let syncCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let profile = ReaderProfile(id: "01950000-0000-7000-8000-000000000001")
        let tokenStore = AppTestTokenStore()
        let authClient = AppMockAuthClient()
        let sessionStore = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient),
            initialState: .signedIn(profile)
        )

        let storeClient = MockBillingStoreClient(purchaseOutcome: .purchased)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: { () async throws(APIError) in
                try await syncCoordinator.syncBilling()
            },
            onBillingSynced: { result in
                sessionStore.applyBillingSync(result)
            }
        )

        coordinator.presentPaywall()
        await coordinator.loadPlans()
        await coordinator.purchaseSelectedPlan()

        #expect(await storeClient.purchasedProductIDs == [SubscriptionProductCatalog.annualProductID])
        #expect(syncBillingCallCount.withLock { $0 } == 1)
        #expect(coordinator.isPaywallPresented == false)
        #expect(coordinator.errorMessage == nil)

        if case let .signedIn(updatedProfile) = sessionStore.state {
            #expect(updatedProfile.entitlement.isActivePro(at: Date()) == true)
            #expect(updatedProfile.quota.voiceMinutesLimit == 120)
            #expect(updatedProfile.quota.reflectionsLimit == 30)
            #expect(updatedProfile.quota.insightsLimit == 30)
        } else {
            Issue.record("Expected signedIn state after billing sync")
        }

        let readContext = ModelContext(container)
        let persistedEntitlement = try #require(try readContext.fetch(FetchDescriptor<LocalEntitlement>()).first)
        #expect(persistedEntitlement.tier == .pro)
        #expect(persistedEntitlement.status == .active)
    }

    @Test
    @MainActor
    func cancelledPurchaseDoesNotCallSyncBillingOrSetError() async {
        let syncCount = Mutex(0)
        let storeClient = MockBillingStoreClient(purchaseOutcome: .cancelled)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(entitlement: EntitlementInfo(tier: .pro, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )

        coordinator.presentPaywall()
        await coordinator.loadPlans()
        await coordinator.purchaseSelectedPlan()

        #expect(syncCount.withLock { $0 } == 0)
        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.isPaywallPresented == true)
    }

    @Test
    @MainActor
    func restorePurchasesReportsNoActiveSubscriptionWhenBackendReturnsFree() async {
        let syncCount = Mutex(0)
        let storeClient = MockBillingStoreClient(restoreResult: false)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(entitlement: EntitlementInfo(tier: .free, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )

        coordinator.presentPaywall()
        await coordinator.restorePurchases()

        #expect(syncCount.withLock { $0 } == 1)
        #expect(coordinator.isPaywallPresented == true)
        #expect(coordinator.statusMessage?.contains("No active Pro subscription") == true)

        coordinator.handlePaywallDismissed()
        #expect(coordinator.statusMessage == nil)
        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.paywallTriggerMessage == nil)
    }

    @Test
    @MainActor
    func successfulPurchasePreservesActivationStatusAcrossPaywallDismiss() async {
        let storeClient = MockBillingStoreClient(purchaseOutcome: .purchased)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(
                        voiceMinutesUsed: 0, voiceMinutesLimit: 120, reflectionsUsed: 0, reflectionsLimit: 30,
                        insightsUsed: 0, insightsLimit: 30)
                )
            },
            onBillingSynced: { _ in }
        )

        coordinator.presentPaywall(reason: "Monthly limit reached.")
        await coordinator.loadPlans()
        await coordinator.purchaseSelectedPlan()

        #expect(coordinator.isPaywallPresented == false)
        #expect(coordinator.statusMessage == "Reflection Read Pro is now active.")

        coordinator.handlePaywallDismissed()
        #expect(coordinator.statusMessage == "Reflection Read Pro is now active.")
        #expect(coordinator.paywallTriggerMessage == nil)
    }

    @Test
    @MainActor
    func pendingPurchaseSetsPendingStatusAndDoesNotCallSyncBilling() async {
        let syncCount = Mutex(0)
        let storeClient = MockBillingStoreClient(purchaseOutcome: .pending)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(entitlement: EntitlementInfo(tier: .pro, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )

        coordinator.presentPaywall()
        await coordinator.loadPlans()
        await coordinator.purchaseSelectedPlan()

        #expect(syncCount.withLock { $0 } == 0)
        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.statusMessage == "Your purchase is pending approval.")
        #expect(coordinator.isPaywallPresented == true)
    }

    @Test
    @MainActor
    func purchaseSyncFailureKeepsPaywallOpenWithRetryGuidance() async {
        let storeClient = MockBillingStoreClient(purchaseOutcome: .purchased)
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: { () async throws(APIError) in
                throw .unavailable("Temporary backend outage")
            },
            onBillingSynced: { _ in }
        )

        coordinator.presentPaywall()
        await coordinator.loadPlans()
        await coordinator.purchaseSelectedPlan()

        #expect(coordinator.isPaywallPresented == true)
        #expect(coordinator.errorMessage?.contains("Restore purchases") == true)
    }

    @Test
    @MainActor
    func purchaseFinishesStoreKitTransactionOnlyAfterSyncSucceeds() async {
        let finishCount = Mutex(0)
        let outcome = BillingPurchaseOutcome.purchased(finishTransaction: {
            finishCount.withLock { $0 += 1 }
        })

        let failingCoordinator = BillingCoordinator(
            storeClient: MockBillingStoreClient(purchaseOutcome: outcome),
            syncBillingHandler: { () async throws(APIError) in
                throw .unavailable("Temporary backend outage")
            },
            onBillingSynced: { _ in }
        )
        await failingCoordinator.loadPlans()
        await failingCoordinator.purchaseSelectedPlan()
        #expect(finishCount.withLock { $0 } == 0)

        let succeedingCoordinator = BillingCoordinator(
            storeClient: MockBillingStoreClient(purchaseOutcome: outcome),
            syncBillingHandler: {
                BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo()
                )
            },
            onBillingSynced: { _ in }
        )
        await succeedingCoordinator.loadPlans()
        await succeedingCoordinator.purchaseSelectedPlan()
        #expect(finishCount.withLock { $0 } == 1)
    }

    @Test
    @MainActor
    func loadPlansWaitsForInFlightIdentifyBeforeCallingStoreClient() async {
        let storeClient = OrderedIdentityStoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                BillingSyncResult(entitlement: EntitlementInfo(tier: .free, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )

        let identifyTask = Task {
            await coordinator.identifyUser(userID: "01950000-0000-7000-8000-000000000701")
        }
        await storeClient.waitUntilIdentifyStarted()

        let loadTask = Task {
            await coordinator.loadPlans(force: true)
        }
        await Task.yield()
        #expect(await storeClient.events == ["identify-start"])

        await storeClient.resumeIdentify()
        await identifyTask.value
        await loadTask.value

        #expect(await storeClient.events == ["identify-start", "identify-end", "loadPlans"])
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func localStoreKitConfigurationLoadsProductsWithTrialAndTriggersSyncBillingOnPurchase() async throws {
        let testSession = try Self.makeStoreKitTestSession()
        defer { testSession.clearTransactions() }

        let syncCount = Mutex(0)
        let syncedEntitlement = Mutex<EntitlementInfo?>(nil)
        let storeClient = StoreKit2StoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(
                        voiceMinutesUsed: 0, voiceMinutesLimit: 120, reflectionsUsed: 0, reflectionsLimit: 30,
                        insightsUsed: 0, insightsLimit: 30)
                )
            },
            onBillingSynced: { result in
                syncedEntitlement.withLock { $0 = result.entitlement }
            },
            observeEntitlementUpdates: true
        )

        await coordinator.identifyUser(userID: "01950000-0000-7000-8000-000000000888")
        coordinator.presentPaywall()
        await coordinator.loadPlans(force: true)

        #expect(coordinator.plans.count == 2)
        let annual = try #require(
            coordinator.plans.first(where: { $0.productID == SubscriptionProductCatalog.annualProductID }))
        let monthly = try #require(
            coordinator.plans.first(where: { $0.productID == SubscriptionProductCatalog.monthlyProductID }))
        #expect(annual.introductoryOfferText == "7-day free trial")
        #expect(annual.savingsBadgeText == "Save 30%")
        #expect(monthly.introductoryOfferText == "7-day free trial")

        await coordinator.purchaseSelectedPlan()

        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.isPaywallPresented == false)
        #expect(syncCount.withLock { $0 } >= 1)
        #expect(syncedEntitlement.withLock { $0 }?.isActivePro(at: Date()) == true)
        #expect(await storeClient.hasActiveLocalProEntitlement() == true)

        await coordinator.resetUser()
    }

    @Test
    @MainActor
    func handleOfferCodeRedemptionIgnoresCancellationAndReportsError() async {
        let syncCount = Mutex(0)
        let coordinator = BillingCoordinator(
            storeClient: MockBillingStoreClient(),
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(entitlement: EntitlementInfo(tier: .pro, status: .active), quota: QuotaInfo())
            },
            onBillingSynced: { _ in }
        )

        await coordinator.handleOfferCodeRedemption(.failure(StoreKitError.userCancelled))
        #expect(syncCount.withLock { $0 } == 0)
        #expect(coordinator.errorMessage == nil)

        await coordinator.handleOfferCodeRedemption(.failure(BillingError.purchaseFailed("Invalid offer code.")))
        #expect(syncCount.withLock { $0 } == 0)
        #expect(coordinator.errorMessage == "Invalid offer code.")
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func localStoreKitOfferCodeRedemptionAppliesFreeMonthAndTriggersSyncBilling() async throws {
        let testSession = try Self.makeStoreKitTestSession()
        defer { testSession.clearTransactions() }

        let syncCount = Mutex(0)
        let syncedEntitlement = Mutex<EntitlementInfo?>(nil)
        let (syncedStream, syncedContinuation) = AsyncStream.makeStream(of: Void.self)
        defer { syncedContinuation.finish() }
        let storeClient = StoreKit2StoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(
                        voiceMinutesUsed: 0, voiceMinutesLimit: 120, reflectionsUsed: 0, reflectionsLimit: 30,
                        insightsUsed: 0, insightsLimit: 30)
                )
            },
            onBillingSynced: { result in
                syncedEntitlement.withLock { $0 = result.entitlement }
                syncedContinuation.yield()
            },
            observeEntitlementUpdates: true
        )

        _ = await storeClient.hasActiveLocalProEntitlement()
        await coordinator.identifyUser(userID: "01950000-0000-7000-8000-000000000889")
        // Allow StoreKit 2's Transaction.updates task to complete initial daemon registration before buyProduct stamps
        // purchaseDate.
        try await Task.sleep(for: .milliseconds(500))

        let transaction = try await testSession.buyProduct(
            identifier: SubscriptionProductCatalog.monthlyProductID,
            options: [.codeOffer(referenceName: "FriendsFreeMonth")]
        )

        #expect(transaction.offer?.type == .code)
        #expect(transaction.offer?.paymentMode == .freeTrial)

        for await _ in syncedStream {
            break
        }

        #expect(syncCount.withLock { $0 } >= 1)
        #expect(syncedEntitlement.withLock { $0 }?.isActivePro(at: Date()) == true)
        #expect(await storeClient.hasActiveLocalProEntitlement() == true)

        await coordinator.resetUser()
    }

    @MainActor
    private static func makeStoreKitTestSession() throws -> SKTestSession {
        let testSession = try SKTestSession(configurationFileNamed: "ReflectionRead")
        testSession.resetToDefaultState()
        testSession.disableDialogs = true
        testSession.clearTransactions()
        resetStoreKitBrokerConnection()
        return testSession
    }

    // SKTestSession opens SKServiceBroker's XPC connection before saving the local StoreKit file on a fresh simulator,
    // so storekitd pins that initial connection to Sandbox. Clearing the cached connection forces StoreKit 2 to reconnect
    // in XcodeTest mode once the local configuration exists.
    @MainActor
    private static func resetStoreKitBrokerConnection() {
        guard let brokerClass = NSClassFromString("SKServiceBroker") as? NSObject.Type else { return }
        let defaultBrokerSelector = NSSelectorFromString("defaultBroker")
        let connectionSelector = NSSelectorFromString("_serviceConnection")
        let invalidatedSelector = NSSelectorFromString("_serviceConnectionInvalidated")
        guard brokerClass.responds(to: defaultBrokerSelector),
            let broker = brokerClass.perform(defaultBrokerSelector)?.takeUnretainedValue() as? NSObject,
            broker.responds(to: connectionSelector),
            broker.responds(to: invalidatedSelector),
            let connection = broker.perform(connectionSelector)?.takeUnretainedValue() as? NSObject
        else { return }

        typealias SetHandlerIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        typealias VoidIMP = @convention(c) (AnyObject, Selector) -> Void

        let connectionClass: AnyClass = type(of: connection)
        for name in ["setInterruptionHandler:", "setInvalidationHandler:"] {
            let selector = NSSelectorFromString(name)
            if let method = class_getInstanceMethod(connectionClass, selector) {
                let imp = unsafeBitCast(method_getImplementation(method), to: SetHandlerIMP.self)
                imp(connection, selector, nil)
            }
        }

        let invalidateSelector = NSSelectorFromString("invalidate")
        if let method = class_getInstanceMethod(connectionClass, invalidateSelector) {
            let imp = unsafeBitCast(method_getImplementation(method), to: VoidIMP.self)
            imp(connection, invalidateSelector)
        }

        if let method = class_getInstanceMethod(brokerClass, invalidatedSelector) {
            let imp = unsafeBitCast(method_getImplementation(method), to: VoidIMP.self)
            imp(broker, invalidatedSelector)
        }
    }
}

private actor OrderedIdentityStoreClient: BillingStoreClientProtocol {
    private(set) var events: [String] = []
    private var identifyStarted = false
    private var identifyResumed = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilIdentifyStarted() async {
        if identifyStarted { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func resumeIdentify() {
        identifyResumed = true
        for waiter in resumeWaiters {
            waiter.resume()
        }
        resumeWaiters.removeAll()
    }

    func identify(userID: String) async {
        events.append("identify-start")
        identifyStarted = true
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()

        if !identifyResumed {
            await withCheckedContinuation { continuation in
                resumeWaiters.append(continuation)
            }
        }
        events.append("identify-end")
    }

    func resetIdentity() async {
        events.append("reset")
    }

    func loadPlans() async throws -> [SubscriptionPlan] {
        events.append("loadPlans")
        return []
    }

    func purchase(productID: String) async throws -> BillingPurchaseOutcome { .cancelled }
    func restorePurchases() async throws -> Bool { false }
}

private actor MockBillingStoreClient: BillingStoreClientProtocol {
    private(set) var identifiedUserIDs: [String] = []
    private(set) var resetCount = 0
    private(set) var purchasedProductIDs: [String] = []

    private let plans: [SubscriptionPlan]
    private let purchaseOutcome: BillingPurchaseOutcome
    private let restoreResult: Bool

    init(
        plans: [SubscriptionPlan] = SubscriptionProductCatalog.applyAnnualSavingsBadges(to: [
            SubscriptionPlan(
                productID: SubscriptionProductCatalog.annualProductID,
                period: .annual,
                title: "Pro Annual",
                localizedPrice: "$24.99",
                decimalPrice: Decimal(string: "24.99")!,
                introductoryOfferText: "7-day free trial"
            ),
            SubscriptionPlan(
                productID: SubscriptionProductCatalog.monthlyProductID,
                period: .monthly,
                title: "Pro Monthly",
                localizedPrice: "$2.99",
                decimalPrice: Decimal(string: "2.99")!,
                introductoryOfferText: "7-day free trial"
            ),
        ]),
        purchaseOutcome: BillingPurchaseOutcome = .purchased,
        restoreResult: Bool = true
    ) {
        self.plans = plans
        self.purchaseOutcome = purchaseOutcome
        self.restoreResult = restoreResult
    }

    func identify(userID: String) async {
        identifiedUserIDs.append(userID)
    }

    func resetIdentity() async {
        resetCount += 1
    }

    func loadPlans() async throws -> [SubscriptionPlan] {
        plans
    }

    func purchase(productID: String) async throws -> BillingPurchaseOutcome {
        purchasedProductIDs.append(productID)
        return purchaseOutcome
    }

    func restorePurchases() async throws -> Bool {
        restoreResult
    }
}
