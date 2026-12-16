import OSLog
import ReflectionReadCore
import SwiftData
import SwiftUI

@main
struct ReflectionReadApp: App {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "ReflectionReadApp"
    )

    @AppStorage("appThemeMode") private var themeMode: AppThemeMode = .system

    private let configuration: AppConfiguration
    private let modelContainer: ModelContainer
    private let syncCoordinator: AppSyncCoordinator?
    @State private var sessionStore: AuthSessionStore
    @State private var billingCoordinator: BillingCoordinator
    @State private var vaultCoordinator: VaultCoordinator
    @State private var selectedTab: AppTab

    init() {
        let configuration = AppConfiguration.current()
        self.configuration = configuration

        let authClient = GRPCAuthClient(endpoint: configuration.endpoint)
        let tokenStore = KeychainTokenStore()
        let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)

        #if DEBUG
            if let previewMode = configuration.launchPreviewMode {
                let previewContainer: ModelContainer
                do {
                    previewContainer = try ModelContainerFactory.makeInMemoryContainer()
                } catch {
                    fatalError("Could not initialize preview ModelContainer: \(error)")
                }
                previewMode.seedPreviewData(into: previewContainer)
                self.modelContainer = previewContainer
                self.syncCoordinator = nil
                _sessionStore = State(
                    initialValue: AuthSessionStore(
                        authClient: authClient,
                        tokenCoordinator: tokenCoordinator,
                        initialState: previewMode.initialAuthState,
                        showAIConsentSheet: previewMode.showsConsentSheet
                    )
                )
                _billingCoordinator = State(
                    initialValue: BillingCoordinator.makePreview(
                        isPaywallPresented: previewMode.showsPaywallSheet
                    )
                )
                _vaultCoordinator = State(
                    initialValue: VaultCoordinator(apiClient: nil, initialState: .needsSetup)
                )
                _selectedTab = State(initialValue: previewMode.initialTab)
                return
            }
        #endif

        let container: ModelContainer
        do {
            container = try ModelContainerFactory.makePersistentContainer()
        } catch {
            Self.logger.fault(
                "Persistent SwiftData store failed to open: \(error.localizedDescription, privacy: .private)")
            fatalError("Could not initialize persistent ModelContainer: \(error)")
        }
        self.modelContainer = container

        let apiClient = GRPCAPIClient(endpoint: configuration.endpoint, tokenCoordinator: tokenCoordinator)
        let mediaClient = URLSessionMediaClient()
        let vaultKeyStore = KeychainVaultKeyStore()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultKeyStore: vaultKeyStore
        )
        self.syncCoordinator = coordinator

        let sessionStore = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            onClearLocalData: {
                await coordinator.wipeLocalData()
            }
        )
        sessionStore.loadLocalProfile = coordinator.loadLocalProfile
        sessionStore.prepareLocalStore = coordinator.prepareLocalStore
        sessionStore.onSeedInitialProfile = { userID, displayName in
            await coordinator.seedInitialProfile(userID: userID, displayName: displayName)
        }
        coordinator.onUnauthenticated = { [weak sessionStore] in
            await sessionStore?.handleUnauthenticatedSession()
        }
        coordinator.onProfileSynced = { [weak sessionStore] profile in
            sessionStore?.applyProfileUpdate(profile)
        }

        let usesRevenueCat = !configuration.revenueCatAppleAPIKey.isEmpty
        let billingStoreClient: any BillingStoreClientProtocol =
            if usesRevenueCat {
                RevenueCatStoreClient(
                    apiKey: configuration.revenueCatAppleAPIKey,
                    entitlementLookupKey: configuration.revenueCatEntitlementLookupKey
                )
            } else {
                StoreKit2StoreClient()
            }
        let billingCoordinator = BillingCoordinator(
            storeClient: billingStoreClient,
            syncBillingHandler: { () async throws(APIError) in
                try await coordinator.syncBilling()
            },
            onBillingSynced: { [weak sessionStore] result in
                sessionStore?.applyBillingSync(result)
            },
            observeEntitlementUpdates: true
        )

        let vaultCoordinator = VaultCoordinator(
            apiClient: apiClient,
            keyStore: vaultKeyStore
        )
        sessionStore.onSessionEnded = vaultCoordinator.handleSignOut
        coordinator.isVaultUnlocked = { [weak vaultCoordinator] in
            vaultCoordinator?.state.isUnlocked == true
        }
        vaultCoordinator.prepareInitialSync = coordinator.prepareInitialSync
        vaultCoordinator.onVaultCreated = { userID in
            await coordinator.handleVaultCreated(userID: userID)
        }
        vaultCoordinator.onVaultUnlocked = { userID in
            coordinator.handleVaultUnlocked(userID: userID)
        }
        vaultCoordinator.onProRequired = { [weak billingCoordinator] message in
            billingCoordinator?.presentPaywall(reason: message)
        }

        _sessionStore = State(initialValue: sessionStore)
        _billingCoordinator = State(initialValue: billingCoordinator)
        _vaultCoordinator = State(initialValue: vaultCoordinator)
        _selectedTab = State(initialValue: .library)
    }

    var body: some Scene {
        WindowGroup {
            makeRootView()
                .modelContainer(modelContainer)
                .preferredColorScheme(resolvedThemeMode.preferredColorScheme)
        }
    }

    private func makeRootView() -> RootView {
        var root = RootView(
            sessionStore: sessionStore,
            billingCoordinator: billingCoordinator,
            vaultCoordinator: vaultCoordinator,
            syncCoordinator: syncCoordinator,
            googleClientID: configuration.googleClientID,
            selectedTab: $selectedTab,
            themeMode: $themeMode
        )
        #if DEBUG
            root.previewLibraryRoute = configuration.launchPreviewMode?.initialLibraryRoute
            root.previewOpensTimeline = configuration.launchPreviewMode?.opensTimeline ?? false
        #endif
        return root
    }

    private var resolvedThemeMode: AppThemeMode {
        #if DEBUG
            if let override = configuration.launchThemeOverride {
                return override
            }
        #endif
        return themeMode
    }
}
