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
            _selectedTab = State(initialValue: previewMode.initialTab)
            return
        }
        #endif

        let container: ModelContainer
        do {
            container = try ModelContainerFactory.makePersistentContainer()
        } catch {
            Self.logger.fault("Persistent SwiftData store failed to open: \(error.localizedDescription, privacy: .private)")
            fatalError("Could not initialize persistent ModelContainer: \(error)")
        }
        self.modelContainer = container

        let apiClient = GRPCAPIClient(endpoint: configuration.endpoint, tokenCoordinator: tokenCoordinator)
        let mediaClient = URLSessionMediaClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient
        )
        self.syncCoordinator = coordinator

        let sessionStore = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            onClearLocalData: {
                await coordinator.wipeLocalData()
            }
        )
        coordinator.onUnauthenticated = { [weak sessionStore] in
            await sessionStore?.handleUnauthenticatedSession()
        }
        _sessionStore = State(initialValue: sessionStore)
        _selectedTab = State(initialValue: .library)
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                sessionStore: sessionStore,
                syncCoordinator: syncCoordinator,
                googleClientID: configuration.googleClientID,
                previewLibraryRoute: resolvedPreviewLibraryRoute,
                previewOpensTimeline: resolvedPreviewOpensTimeline,
                selectedTab: $selectedTab,
                themeMode: $themeMode
            )
            .modelContainer(modelContainer)
            .preferredColorScheme(resolvedThemeMode.preferredColorScheme)
        }
    }

    private var resolvedThemeMode: AppThemeMode {
        #if DEBUG
        if let override = configuration.launchThemeOverride {
            return override
        }
        #endif
        return themeMode
    }

    private var resolvedPreviewLibraryRoute: LibraryRoute? {
        #if DEBUG
        configuration.launchPreviewMode?.initialLibraryRoute
        #else
        nil
        #endif
    }

    private var resolvedPreviewOpensTimeline: Bool {
        #if DEBUG
        configuration.launchPreviewMode?.opensTimeline ?? false
        #else
        false
        #endif
    }
}
