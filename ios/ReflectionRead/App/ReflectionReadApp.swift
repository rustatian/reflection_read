import ReflectionReadCore
import SwiftUI

@main
struct ReflectionReadApp: App {
    @AppStorage("appThemeMode") private var themeMode: AppThemeMode = .system

    private let configuration: AppConfiguration
    @State private var sessionStore: AuthSessionStore
    @State private var selectedTab: AppTab

    init() {
        let configuration = AppConfiguration.current()
        self.configuration = configuration

        let authClient = GRPCAuthClient(endpoint: configuration.endpoint)
        let tokenStore = KeychainTokenStore()
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)

        #if DEBUG
        if let previewMode = configuration.launchPreviewMode {
            _sessionStore = State(
                initialValue: AuthSessionStore(
                    authClient: authClient,
                    tokenCoordinator: coordinator,
                    initialState: previewMode.initialAuthState,
                    showAIConsentSheet: previewMode.showsConsentSheet
                )
            )
            _selectedTab = State(initialValue: previewMode.initialTab)
            return
        }
        #endif

        _sessionStore = State(
            initialValue: AuthSessionStore(
                authClient: authClient,
                tokenCoordinator: coordinator
            )
        )
        _selectedTab = State(initialValue: .library)
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                sessionStore: sessionStore,
                googleClientID: configuration.googleClientID,
                selectedTab: $selectedTab,
                themeMode: $themeMode
            )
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
}
