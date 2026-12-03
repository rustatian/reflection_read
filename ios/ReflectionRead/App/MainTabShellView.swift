import ReflectionReadCore
import SwiftUI

struct MainTabShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    let profile: ReaderProfile
    let sessionStore: AuthSessionStore
    let syncCoordinator: AppSyncCoordinator?
    var previewLibraryRoute: LibraryRoute?
    @Binding var selectedTab: AppTab
    @Binding var themeMode: AppThemeMode

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        TabView(selection: $selectedTab) {
            Tab("Library", systemImage: "book", value: AppTab.library) {
                LibraryShellView(
                    syncCoordinator: syncCoordinator,
                    hasAIConsent: profile.hasAIConsent,
                    onRequestAIConsent: {
                        sessionStore.presentAIConsent()
                    },
                    onSelectProfile: {
                        selectedTab = .me
                    },
                    previewInitialRoute: previewLibraryRoute
                )
            }

            Tab("Insights", systemImage: "chart.bar", value: AppTab.insights) {
                InsightsShellView()
            }

            Tab("Me", systemImage: "person", value: AppTab.me) {
                MeShellView(
                    profile: profile,
                    sessionStore: sessionStore,
                    themeMode: $themeMode
                )
            }
        }
        .tint(palette.accent)
    }
}
