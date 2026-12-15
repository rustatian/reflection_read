import ReflectionReadCore
import SwiftUI

extension EnvironmentValues {
    @Entry var libraryIsReadOnly = false
    @Entry var libraryTransfersEnabled = true
}

struct MainTabShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    let profile: ReaderProfile
    let sessionStore: AuthSessionStore
    let billingCoordinator: BillingCoordinator
    let vaultCoordinator: VaultCoordinator
    let syncCoordinator: AppSyncCoordinator?
    @Binding var selectedTab: AppTab
    @Binding var themeMode: AppThemeMode
    #if DEBUG
        var previewLibraryRoute: LibraryRoute?
        var previewOpensTimeline: Bool = false
    #endif

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        TabView(selection: $selectedTab) {
            Tab("Library", systemImage: "book", value: AppTab.library) {
                makeLibraryShell()
            }

            if !sessionStore.isLocalOnly {
                Tab("Insights", systemImage: "chart.bar", value: AppTab.insights) {
                    makeInsightsShell()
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
        }
        .environment(\.libraryIsReadOnly, sessionStore.isLocalOnly)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if sessionStore.isLocalOnly {
                HStack(spacing: 12) {
                    Text(
                        sessionStore.isValidating
                            ? "You can read while we check your account."
                            : "Read-only. We could not verify your account."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !sessionStore.isValidating {
                        Button {
                            Task { await sessionStore.retryValidation() }
                        } label: {
                            Text("Try again")
                                .font(AppTypography.footnote.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(.rect)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 50)
                .background(.regularMaterial)
            }
        }
        .tint(palette.accent)
    }

    private func makeLibraryShell() -> LibraryShellView {
        #if DEBUG
            LibraryShellView(
                syncCoordinator: syncCoordinator,
                fallbackEntitlement: profile.entitlement,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) },
                onSelectProfile: { selectedTab = .me },
                previewInitialRoute: previewLibraryRoute
            )
        #else
            LibraryShellView(
                syncCoordinator: syncCoordinator,
                fallbackEntitlement: profile.entitlement,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) },
                onSelectProfile: { selectedTab = .me }
            )
        #endif
    }

    private func makeInsightsShell() -> InsightsShellView {
        #if DEBUG
            InsightsShellView(
                syncCoordinator: syncCoordinator,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) },
                previewOpensTimeline: previewOpensTimeline
            )
        #else
            InsightsShellView(
                syncCoordinator: syncCoordinator,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) }
            )
        #endif
    }
}
