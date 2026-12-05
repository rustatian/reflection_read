import ReflectionReadCore
import SwiftUI

struct MainTabShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    let profile: ReaderProfile
    let sessionStore: AuthSessionStore
    let billingCoordinator: BillingCoordinator
    let vaultCoordinator: VaultCoordinator
    let syncCoordinator: AppSyncCoordinator?
    var previewLibraryRoute: LibraryRoute?
    var previewOpensTimeline: Bool = false
    @Binding var selectedTab: AppTab
    @Binding var themeMode: AppThemeMode

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        TabView(selection: $selectedTab) {
            Tab("Library", systemImage: "book", value: AppTab.library) {
                LibraryShellView(
                    syncCoordinator: syncCoordinator,
                    fallbackEntitlement: profile.entitlement,
                    hasAIConsent: profile.hasAIConsent,
                    onRequestAIConsent: {
                        sessionStore.presentAIConsent()
                    },
                    onUpgradeToPro: { reason in
                        billingCoordinator.presentPaywall(reason: reason)
                    },
                    onSelectProfile: {
                        selectedTab = .me
                    },
                    previewInitialRoute: previewLibraryRoute
                )
            }

            Tab("Insights", systemImage: "chart.bar", value: AppTab.insights) {
                InsightsShellView(
                    syncCoordinator: syncCoordinator,
                    hasAIConsent: profile.hasAIConsent,
                    onRequestAIConsent: {
                        sessionStore.presentAIConsent()
                    },
                    onUpgradeToPro: { reason in
                        billingCoordinator.presentPaywall(reason: reason)
                    },
                    previewOpensTimeline: previewOpensTimeline
                )
            }

            Tab("Me", systemImage: "person", value: AppTab.me) {
                MeShellView(
                    profile: profile,
                    sessionStore: sessionStore,
                    billingCoordinator: billingCoordinator,
                    vaultCoordinator: vaultCoordinator,
                    syncCoordinator: syncCoordinator,
                    themeMode: $themeMode
                )
            }
        }
        .tint(palette.accent)
    }
}
