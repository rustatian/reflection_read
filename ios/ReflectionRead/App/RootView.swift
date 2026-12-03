import GoogleSignIn
import SwiftUI

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var sessionStore: AuthSessionStore
    let syncCoordinator: AppSyncCoordinator?
    let googleClientID: String
    var previewLibraryRoute: LibraryRoute?
    var previewOpensTimeline: Bool = false
    @Binding var selectedTab: AppTab
    @Binding var themeMode: AppThemeMode

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        Group {
            switch sessionStore.state {
            case .restoring:
                VStack(spacing: 14) {
                    BrandBookMarkView(size: 36)
                    ProgressView()
                        .tint(palette.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas.ignoresSafeArea())

            case .signedOut:
                SignInView(
                    sessionStore: sessionStore,
                    googleClientID: googleClientID
                )

            case let .signedIn(profile):
                MainTabShellView(
                    profile: profile,
                    sessionStore: sessionStore,
                    syncCoordinator: syncCoordinator,
                    previewLibraryRoute: previewLibraryRoute,
                    previewOpensTimeline: previewOpensTimeline,
                    selectedTab: $selectedTab,
                    themeMode: $themeMode
                )
            }
        }
        .sheet(
            isPresented: $sessionStore.showAIConsentSheet,
            onDismiss: { sessionStore.handleConsentSheetDismissed() }
        ) {
            AIConsentSheetView(sessionStore: sessionStore)
                .presentationDetents([.large])
                .interactiveDismissDisabled(sessionStore.isSavingConsent)
        }
        .task {
            await sessionStore.restoreSession()
        }
        .onChange(of: sessionStore.state) { oldState, newState in
            guard let syncCoordinator else { return }
            if case let .signedIn(newProfile) = newState {
                syncCoordinator.startMonitoring()
                let grantedConsentNow: Bool = if case let .signedIn(oldProfile) = oldState {
                    !oldProfile.hasAIConsent && newProfile.hasAIConsent
                } else {
                    false
                }
                Task {
                    await syncCoordinator.syncNow(ignoreBackoff: grantedConsentNow)
                }
            } else {
                syncCoordinator.stopMonitoring()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, case .signedIn = sessionStore.state, let syncCoordinator else { return }
            Task {
                await syncCoordinator.syncNow(ignoreBackoff: false)
            }
        }
        .onOpenURL { url in
            GIDSignIn.sharedInstance.handle(url)
        }
    }
}
