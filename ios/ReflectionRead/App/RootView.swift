import GoogleSignIn
import SwiftUI

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var sessionStore: AuthSessionStore
    let googleClientID: String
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
        .onOpenURL { url in
            GIDSignIn.sharedInstance.handle(url)
        }
    }
}
