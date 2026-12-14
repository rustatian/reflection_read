import GoogleSignIn
import ReflectionReadCore
import SwiftUI

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var sessionStore: AuthSessionStore
    @Bindable var billingCoordinator: BillingCoordinator
    @Bindable var vaultCoordinator: VaultCoordinator
    let syncCoordinator: AppSyncCoordinator?
    let googleClientID: String
    @Binding var selectedTab: AppTab
    @Binding var themeMode: AppThemeMode
    #if DEBUG
        var previewLibraryRoute: LibraryRoute?
        var previewOpensTimeline: Bool = false
    #endif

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
                makeMainTabShell(profile: profile)
            }
        }
        .sheet(
            isPresented: $sessionStore.showAIConsentSheet,
            onDismiss: {
                sessionStore.handleConsentSheetDismissed()
                presentVaultUnlockIfReady()
            }
        ) {
            AIConsentSheetView(sessionStore: sessionStore)
                .presentationDetents([.large])
                .interactiveDismissDisabled(sessionStore.isSavingConsent)
        }
        .sheet(
            isPresented: $billingCoordinator.isPaywallPresented,
            onDismiss: {
                billingCoordinator.handlePaywallDismissed()
                presentVaultUnlockIfReady()
            }
        ) {
            ProPaywallSheetView(billingCoordinator: billingCoordinator)
                .presentationDetents([.large])
        }
        .sheet(
            item: $vaultCoordinator.activeSheet,
            onDismiss: { vaultCoordinator.handleSheetDismissed() }
        ) { sheet in
            if case let .signedIn(profile) = sessionStore.state {
                switch sheet {
                case .setup:
                    VaultSetupSheetView(userID: profile.id, coordinator: vaultCoordinator)
                        .presentationDetents([.large])
                case .unlock:
                    VaultUnlockSheetView(userID: profile.id, coordinator: vaultCoordinator)
                        .presentationDetents([.large])
                case .rotate:
                    VaultRotateKeySheetView(userID: profile.id, coordinator: vaultCoordinator)
                        .presentationDetents([.large])
                }
            }
        }
        .task {
            await sessionStore.restoreSession()
        }
        .onChange(of: sessionStore.state) { oldState, newState in
            if case let .signedIn(newProfile) = newState {
                let previousUserID: String? =
                    if case let .signedIn(oldProfile) = oldState {
                        oldProfile.id
                    } else {
                        nil
                    }
                syncCoordinator?.setActiveUserID(newProfile.id)
                if previousUserID != newProfile.id {
                    Task {
                        await billingCoordinator.identifyUser(userID: newProfile.id)
                    }
                    vaultCoordinator.startRefresh(userID: newProfile.id)
                }
                guard let syncCoordinator else { return }
                syncCoordinator.startMonitoring()
                let consentChangedNow: Bool =
                    if case let .signedIn(oldProfile) = oldState {
                        oldProfile.hasAIConsent != newProfile.hasAIConsent
                    } else {
                        false
                    }
                let proBecameActiveNow: Bool =
                    if case let .signedIn(oldProfile) = oldState {
                        !oldProfile.entitlement.isActivePro(at: Date())
                            && newProfile.entitlement.isActivePro(at: Date())
                    } else {
                        false
                    }
                if previousUserID != newProfile.id || consentChangedNow || proBecameActiveNow {
                    let shouldIgnoreBackoff = consentChangedNow || proBecameActiveNow
                    Task {
                        await syncCoordinator.applyAccountMetadata(newProfile)
                        await syncCoordinator.syncNow(ignoreBackoff: shouldIgnoreBackoff)
                    }
                }
                if proBecameActiveNow {
                    vaultCoordinator.startRefresh(userID: newProfile.id)
                }
            } else {
                if case let .signedIn(oldProfile) = oldState {
                    vaultCoordinator.handleSignOut(userID: oldProfile.id)
                    Task {
                        await billingCoordinator.resetUser()
                    }
                }
                syncCoordinator?.setActiveUserID(nil)
                syncCoordinator?.stopMonitoring()
            }
        }
        .onChange(of: vaultCoordinator.state) { _, _ in
            presentVaultUnlockIfReady()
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

    private func makeMainTabShell(profile: ReaderProfile) -> MainTabShellView {
        var shell = MainTabShellView(
            profile: profile,
            sessionStore: sessionStore,
            billingCoordinator: billingCoordinator,
            vaultCoordinator: vaultCoordinator,
            syncCoordinator: syncCoordinator,
            selectedTab: $selectedTab,
            themeMode: $themeMode
        )
        #if DEBUG
            shell.previewLibraryRoute = previewLibraryRoute
            shell.previewOpensTimeline = previewOpensTimeline
        #endif
        return shell
    }

    private func presentVaultUnlockIfReady() {
        guard case .signedIn = sessionStore.state,
            !sessionStore.showAIConsentSheet,
            !billingCoordinator.isPaywallPresented
        else {
            return
        }
        vaultCoordinator.presentUnlockIfNeeded()
    }
}
