import Foundation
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
            name: "standard 6.99 monthly vs 49.99 annual saves 40 percent",
            monthly: Decimal(string: "6.99")!,
            annual: Decimal(string: "49.99")!,
            expectedPercent: 40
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
        TrialTextCase(name: "one week formats as 7-day free trial", unit: .week, value: 1, expected: "7-day free trial"),
        TrialTextCase(name: "three days formats as 3-day free trial", unit: .day, value: 3, expected: "3-day free trial"),
        TrialTextCase(name: "one month formats as singular 1-month free trial", unit: .month, value: 1, expected: "1-month free trial"),
        TrialTextCase(name: "two months formats as plural 2-month free trial", unit: .month, value: 2, expected: "2-month free trial"),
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
            loadedProductIDs: [SubscriptionProductCatalog.annualProductID, SubscriptionProductCatalog.monthlyProductID],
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
            syncBillingHandler: { BillingSyncResult(entitlement: EntitlementInfo(tier: .free, status: .active), quota: QuotaInfo()) },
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

        let apiClient = BillingStubAPIClient(
            syncResult: BillingSyncResult(
                entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                quota: QuotaInfo(voiceMinutesUsed: 3.5, voiceMinutesLimit: 300, reflectionsUsed: 1, reflectionsLimit: 150)
            )
        )
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "billing-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let syncCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: NoopBillingMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let profile = ReaderProfile(id: "01950000-0000-7000-8000-000000000001", displayName: "Olga")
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
        #expect(await apiClient.syncBillingCallCount == 1)
        #expect(coordinator.isPaywallPresented == false)
        #expect(coordinator.errorMessage == nil)

        if case let .signedIn(updatedProfile) = sessionStore.state {
            #expect(updatedProfile.entitlement.isActivePro(at: Date()) == true)
            #expect(updatedProfile.quota.voiceMinutesLimit == 300)
            #expect(updatedProfile.quota.reflectionsLimit == 150)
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
                    quota: QuotaInfo(voiceMinutesUsed: 0, voiceMinutesLimit: 300, reflectionsUsed: 0, reflectionsLimit: 150)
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
    func loadPlansWaitsForInFlightIdentifyBeforeCallingStoreClient() async {
        let storeClient = OrderedIdentityStoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: { BillingSyncResult(entitlement: EntitlementInfo(tier: .free, status: .active), quota: QuotaInfo()) },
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
        let testSession = try SKTestSession(configurationFileNamed: "ReflectionRead")
        defer { testSession.clearTransactions() }
        testSession.resetToDefaultState()
        testSession.disableDialogs = true
        testSession.clearTransactions()

        let syncCount = Mutex(0)
        let syncedEntitlement = Mutex<EntitlementInfo?>(nil)
        let storeClient = StoreKit2StoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(voiceMinutesUsed: 0, voiceMinutesLimit: 300, reflectionsUsed: 0, reflectionsLimit: 150)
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
        let annual = try #require(coordinator.plans.first(where: { $0.productID == SubscriptionProductCatalog.annualProductID }))
        let monthly = try #require(coordinator.plans.first(where: { $0.productID == SubscriptionProductCatalog.monthlyProductID }))
        #expect(annual.introductoryOfferText == "7-day free trial")
        #expect(annual.savingsBadgeText == "Save 40%")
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
        let testSession = try SKTestSession(configurationFileNamed: "ReflectionRead")
        defer { testSession.clearTransactions() }
        testSession.resetToDefaultState()
        testSession.disableDialogs = true
        testSession.clearTransactions()

        let syncCount = Mutex(0)
        let syncedEntitlement = Mutex<EntitlementInfo?>(nil)
        let storeClient = StoreKit2StoreClient()
        let coordinator = BillingCoordinator(
            storeClient: storeClient,
            syncBillingHandler: {
                syncCount.withLock { $0 += 1 }
                return BillingSyncResult(
                    entitlement: EntitlementInfo(tier: .pro, status: .active, willRenew: true),
                    quota: QuotaInfo(voiceMinutesUsed: 0, voiceMinutesLimit: 300, reflectionsUsed: 0, reflectionsLimit: 150)
                )
            },
            onBillingSynced: { result in
                syncedEntitlement.withLock { $0 = result.entitlement }
            },
            observeEntitlementUpdates: true
        )

        await coordinator.identifyUser(userID: "01950000-0000-7000-8000-000000000889")
        let transaction = try await testSession.buyProduct(
            identifier: SubscriptionProductCatalog.monthlyProductID,
            options: [.codeOffer(referenceName: "FriendsFreeMonth")]
        )

        #expect(transaction.offer?.type == .code)
        #expect(transaction.offer?.paymentMode == .freeTrial)

        for _ in 0..<40 where syncCount.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(syncCount.withLock { $0 } >= 1)
        #expect(syncedEntitlement.withLock { $0 }?.isActivePro(at: Date()) == true)
        #expect(await storeClient.hasActiveLocalProEntitlement() == true)

        await coordinator.resetUser()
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
                localizedPrice: "$49.99",
                decimalPrice: Decimal(string: "49.99")!,
                introductoryOfferText: "7-day free trial"
            ),
            SubscriptionPlan(
                productID: SubscriptionProductCatalog.monthlyProductID,
                period: .monthly,
                title: "Pro Monthly",
                localizedPrice: "$6.99",
                decimalPrice: Decimal(string: "6.99")!,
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

private actor BillingStubAPIClient: APIClientProtocol {
    private(set) var syncBillingCallCount = 0
    private let syncResult: BillingSyncResult

    init(syncResult: BillingSyncResult) {
        self.syncResult = syncResult
    }

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        syncBillingCallCount += 1
        return syncResult
    }

    func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO { DeltaPageDTO(nextCursor: cursor, hasMore: false, serverTime: Date()) }
    func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("unused") }
    func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO { throw .unavailable("unused") }
    func deleteBook(id: String, idempotencyKey: String) async throws(APIError) {}
    func initBookCoverUpload(userBookID: String, contentType: String, sizeBytes: Int64, idempotencyKey: String) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult { throw .unavailable("unused") }
    func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func deleteNote(id: String, idempotencyKey: String) async throws(APIError) {}
    func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO { throw .unavailable("unused") }
    func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL { throw .unavailable("unused") }
    func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult { throw .unavailable("unused") }
    func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO { throw .unavailable("unused") }
    func deleteAction(id: String, idempotencyKey: String) async throws(APIError) {}
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { [] }
    func suggestSkills(catalogBookID: String?, title: String, author: String, subjects: [String]) async throws(APIError) -> [String] { [] }
    func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO { throw .unavailable("unused") }
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult { throw .unavailable("unused") }
    func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile { throw .unavailable("unused") }
    func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo { throw .unavailable("unused") }
    func deleteMe() async throws(APIError) {}
    func exportMyData() async throws(APIError) -> DataExportArchive { throw .unavailable("unused") }
}

private struct NoopBillingMediaClient: MediaTransferClientProtocol {
    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {}
}
