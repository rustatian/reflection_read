import SwiftUI

struct EncryptionVaultCardView: View {
    let userID: String
    let isPro: Bool
    let vaultCoordinator: VaultCoordinator
    let billingCoordinator: BillingCoordinator
    let syncCoordinator: AppSyncCoordinator?

    @State private var isUpdatingVault = false
    @State private var showDelayedProgress = false
    @State private var syncToggle = false

    private var syncIsOn: Bool {
        guard syncCoordinator?.isLibrarySyncPaused != true else { return false }
        switch vaultCoordinator.state {
        case .unlocked, .needsUnlock: return true
        default: return false
        }
    }

    private var showsSyncProgress: Bool {
        vaultCoordinator.isWorking || (isUpdatingVault && showDelayedProgress)
    }

    var body: some View {
        Section {
            switch vaultCoordinator.state {
            case .unknown:
                ProgressView("Checking library sync…")
            case let .unavailable(message):
                InlineErrorBannerView(
                    message: message, style: .error, retryTitle: "Try again",
                    onRetry: { Task { await vaultCoordinator.retryUnavailableVault(userID: userID) } }
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            case .needsSetup where !isPro:
                Button("Upgrade to Pro to sync your library") { billingCoordinator.presentPaywall(reason: nil) }
            default:
                Toggle(isOn: $syncToggle) {
                    HStack(spacing: 8) {
                        Text("Sync library")
                        if showsSyncProgress {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Updating sync")
                        }
                    }
                }
                .disabled(showsSyncProgress)
                if !isPro {
                    Button("Renew Pro to upload changes") { billingCoordinator.presentPaywall(reason: nil) }
                }
                recoveryOptions
                    .disabled(showsSyncProgress)
            }
            if let message = vaultCoordinator.errorMessage {
                InlineErrorBannerView(message: message, style: .error, onDismiss: vaultCoordinator.clearError)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            }
        } header: {
            Text("Library")
        } footer: {
            if let explanation {
                Text(explanation)
            }
        }
        .task(id: isUpdatingVault) {
            guard isUpdatingVault else {
                showDelayedProgress = false
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, isUpdatingVault else { return }
            showDelayedProgress = true
        }
        .onChange(of: syncIsOn, initial: true) { _, enabled in
            if !isUpdatingVault {
                syncToggle = enabled
            }
        }
        .onChange(of: syncToggle) { _, enabled in
            guard enabled != syncIsOn else { return }
            changeSync(enabled)
        }
    }

    private var explanation: LocalizedStringKey? {
        switch vaultCoordinator.state {
        case .unknown, .unavailable:
            nil
        case .needsSetup where !isPro:
            "Your library stays on this iPhone. Pro lets you sync it across devices with end-to-end encryption."
        case .needsSetup where vaultCoordinator.hasPendingSetup:
            "Setup is incomplete. Turn on sync to use iCloud Keychain or choose manual setup."
        case .needsSetup:
            "Sync is off on this iPhone. When you turn it on, the app encrypts your library and uses iCloud Keychain."
        case .needsUnlock where syncIsOn:
            vaultCoordinator.hasFinishedWaitingForKey
                ? "Your library is still locked. Check iCloud Keychain or use your recovery code."
                : "Waiting for iCloud Keychain. You can still read saved books."
        case .unlocked where syncIsOn && !isPro:
            "You can still restore saved content. Uploads are paused."
        case .unlocked where syncIsOn:
            vaultCoordinator.state.isSyncedToICloud
                ? "Your iPhone encrypts your library before upload. Sync uses iCloud Keychain."
                : "Your iPhone encrypts your library before upload. Keep your recovery code in a safe place."
        default:
            "Sync is off on this iPhone. Your saved library and cloud copy stay in place."
        }
    }

    @ViewBuilder
    private var recoveryOptions: some View {
        switch vaultCoordinator.state {
        case .needsSetup:
            Button("Set up without iCloud Keychain") { vaultCoordinator.presentSheet(.setup) }
        case .needsUnlock:
            if syncIsOn {
                Button("Try again") { changeSync(true) }
                Button("Use recovery code") { vaultCoordinator.presentSheet(.unlock) }
            }
            showRecoveryCodeButton
        case .unlocked:
            DisclosureGroup("Recovery options") {
                Text(
                    "Save your recovery code outside this iPhone. If you lose the code and all your devices, Reflection Read cannot restore your library."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                showRecoveryCodeButton
                if isPro {
                    Button("Replace recovery code") { vaultCoordinator.presentSheet(.rotate) }
                }
            }
        case .unknown, .unavailable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var showRecoveryCodeButton: some View {
        if vaultCoordinator.hasSavedRecoveryCode {
            Button("Show recovery code") { vaultCoordinator.presentSheet(.recoveryCode) }
        }
    }

    private func changeSync(_ enabled: Bool) {
        guard let syncCoordinator, !isUpdatingVault, !vaultCoordinator.isWorking else {
            syncToggle = syncIsOn
            return
        }
        vaultCoordinator.clearError()
        if !enabled {
            syncCoordinator.updateLibrarySyncPaused(true, userID: userID)
            syncToggle = syncIsOn
            return
        }
        if vaultCoordinator.state.isUnlocked {
            syncCoordinator.updateLibrarySyncPaused(false, userID: userID)
            syncCoordinator.handleVaultUnlocked(userID: userID)
            syncToggle = syncIsOn
            return
        }
        if case .needsUnlock = vaultCoordinator.state {
            syncCoordinator.updateLibrarySyncPaused(false, userID: userID)
            runVaultUpdate { await vaultCoordinator.retryKeychainUnlock(userID: userID, manual: true) }
            return
        }
        if isPro {
            runVaultUpdate { await vaultCoordinator.enableAutomaticSync(userID: userID) }
            return
        }
        syncToggle = syncIsOn
    }

    private func runVaultUpdate(_ operation: @escaping @MainActor () async -> Void) {
        isUpdatingVault = true
        Task {
            defer {
                isUpdatingVault = false
                showDelayedProgress = false
                syncToggle = syncIsOn
            }
            await operation()
        }
    }
}
