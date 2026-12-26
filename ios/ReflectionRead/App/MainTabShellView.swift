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
            Tab("Library", systemImage: "text.book.closed", value: AppTab.library) {
                makeLibraryShell()
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if sessionStore.isLocalOnly {
                            LocalReadingStatusView(
                                isValidating: sessionStore.isValidating,
                                onRetry: { Task { await sessionStore.retryValidation() } }
                            )
                        }
                    }
            }

            Tab("Insights", systemImage: "chart.bar", value: AppTab.insights) {
                if sessionStore.isLocalOnly {
                    LocalAccountCheckView(
                        explanation:
                            "Connect to the internet to open your insights. You can still read saved books in Library.",
                        isValidating: sessionStore.isValidating,
                        onRetry: { Task { await sessionStore.retryValidation() } }
                    )
                } else {
                    makeInsightsShell()
                }
            }

            Tab("Me", systemImage: "person", value: AppTab.me) {
                if sessionStore.isLocalOnly {
                    LocalAccountCheckView(
                        explanation:
                            "Connect to the internet to open your settings. You can still read saved books in Library.",
                        isValidating: sessionStore.isValidating,
                        onRetry: { Task { await sessionStore.retryValidation() } }
                    )
                } else {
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
        .tabBarMinimizeBehavior(.onScrollDown)
        .environment(\.libraryIsReadOnly, sessionStore.isLocalOnly)
        .tint(palette.accent)
    }

    private func makeLibraryShell() -> LibraryShellView {
        #if DEBUG
            var shell = LibraryShellView(
                syncCoordinator: syncCoordinator,
                fallbackEntitlement: profile.entitlement,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) },
                onSelectProfile: { selectedTab = .me },
                previewInitialRoute: previewLibraryRoute
            )
        #else
            var shell = LibraryShellView(
                syncCoordinator: syncCoordinator,
                fallbackEntitlement: profile.entitlement,
                hasAIConsent: profile.hasAIConsent,
                onRequestAIConsent: { sessionStore.presentAIConsent() },
                onUpgradeToPro: { reason in billingCoordinator.presentPaywall(reason: reason) },
                onSelectProfile: { selectedTab = .me }
            )
        #endif
        shell.showsLatestNote = sessionStore.isLocalOnly && !sessionStore.isValidating
        return shell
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

private struct LocalReadingStatusView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let isValidating: Bool
    let onRetry: () -> Void

    private var readingStatusText: LocalizedStringKey {
        if dynamicTypeSize.isAccessibilitySize {
            return isValidating ? "Checking account…" : "Read only"
        }
        return isValidating
            ? "You can read while we check your account."
            : "Reading offline. Editing needs an account check."
    }

    var body: some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))

        layout {
            Text(readingStatusText)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !isValidating {
                LocalAccountRetryButton(action: onRetry)
                    .fontWeight(.semibold)
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                    .accessibilityHint("Check your account to enable editing.")
            }
        }
        .font(AppTypography.footnote)
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .frame(minHeight: 50)
        .background(.regularMaterial)
    }
}

private struct LocalAccountCheckView: View {
    @Environment(\.colorScheme) private var colorScheme
    let explanation: LocalizedStringKey
    let isValidating: Bool
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            if isValidating {
                ProgressView("Checking your account")
            } else {
                Label("Check your account", systemImage: "person.crop.circle")
            }
        } description: {
            if !isValidating {
                Text(explanation)
            }
        } actions: {
            if !isValidating {
                LocalAccountRetryButton(action: onRetry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .background(AppPalette.forColorScheme(colorScheme).canvas)
    }
}

private struct LocalAccountRetryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Try again")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
    }
}
