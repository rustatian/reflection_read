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
            case .restoring,
                .signedOut where sessionStore.isSigningOut:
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
                    .environment(\.libraryTransfersEnabled, transfersEnabled)
            }
        }
        .sheet(
            isPresented: $sessionStore.showAIConsentSheet,
            onDismiss: {
                sessionStore.handleConsentSheetDismissed()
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
                case .recoveryCode:
                    RecoveryCodeSheetView(userID: profile.id, coordinator: vaultCoordinator)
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
        .onChange(of: verifiedProfile) { previous, current in
            accountChanged(from: previous, to: current)
        }
        .onChange(of: sessionStore.state == .signedOut) { _, signedOut in
            if signedOut { selectedTab = .library }
        }
        .task(id: waitingForKey) {
            guard let userID = waitingForKey else { return }
            for delay in [2, 8, 20] {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard waitingForKey == userID else { return }
                if vaultCoordinator.activeSheet != nil { continue }
                if await vaultCoordinator.retryKeychainUnlock(userID: userID) { return }
            }
            guard !Task.isCancelled, waitingForKey == userID else { return }
            vaultCoordinator.finishWaitingForKey()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                if sessionStore.isLocalOnly {
                    await sessionStore.retryValidation()
                } else if let profile = verifiedProfile {
                    if let userID = waitingForKey, vaultCoordinator.activeSheet == nil,
                        await vaultCoordinator.retryKeychainUnlock(userID: userID)
                    {
                        return
                    }
                    if case .unavailable = vaultCoordinator.state, syncCoordinator?.isLibrarySyncPaused != true {
                        await vaultCoordinator.refreshStatus(userID: profile.id)
                    }
                    await syncCoordinator?.syncNow(refreshAccountIfPaused: true)
                }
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

    private var verifiedProfile: ReaderProfile? {
        guard !sessionStore.isLocalOnly, case let .signedIn(profile) = sessionStore.state else { return nil }
        return profile
    }

    private var transfersEnabled: Bool {
        verifiedProfile != nil && vaultCoordinator.state.isUnlocked && syncCoordinator?.isLibrarySyncPaused != true
    }

    private var waitingForKey: String? {
        guard case .needsUnlock = vaultCoordinator.state, syncCoordinator?.isLibrarySyncPaused != true else {
            return nil
        }
        return verifiedProfile?.id
    }

    private func accountChanged(from previous: ReaderProfile?, to profile: ReaderProfile?) {
        guard let profile else {
            syncCoordinator?.setActiveUserID(nil)
            syncCoordinator?.stopMonitoring()
            Task { await billingCoordinator.resetUser() }
            return
        }

        let isNewAccount = previous?.id != profile.id
        let now = Date()
        let proBecameActive =
            previous?.entitlement.isActivePro(at: now) == false
            && profile.entitlement.isActivePro(at: now)
        if isNewAccount {
            syncCoordinator?.setActiveUserID(profile.id)
            syncCoordinator?.startMonitoring()
            Task { await billingCoordinator.identifyUser(userID: profile.id) }
        }
        let needsVaultCheck = isNewAccount || proBecameActive
        guard needsVaultCheck || previous?.hasAIConsent != profile.hasAIConsent else { return }
        Task {
            guard let current = verifiedProfile, current.id == profile.id else { return }
            await syncCoordinator?.syncNow(ignoreBackoff: !isNewAccount, freshProfile: current) {
                if needsVaultCheck {
                    await vaultCoordinator.refreshStatus(userID: current.id)
                }
            }
        }
    }
}
