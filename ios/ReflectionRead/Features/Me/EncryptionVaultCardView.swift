import SwiftUI

struct EncryptionVaultCardView: View {
    let userID: String
    let isPro: Bool
    let vaultCoordinator: VaultCoordinator
    let billingCoordinator: BillingCoordinator
    let syncCoordinator: AppSyncCoordinator?

    @State private var changingSync = false

    private var syncIsOn: Bool {
        guard syncCoordinator?.isLibrarySyncPaused != true else { return false }
        switch vaultCoordinator.state {
        case .unlocked, .needsUnlock: return true
        default: return false
        }
    }

    private var syncSelection: Binding<Bool> {
        Binding(get: { syncIsOn }, set: changeSync)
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
            case .needsSetup where !isPro:
                Button("Upgrade to Pro to sync your library") { billingCoordinator.presentPaywall(reason: nil) }
            default:
                Toggle("Sync library", isOn: syncSelection)
                if changingSync || vaultCoordinator.isWorking {
                    ProgressView("Updating sync…")
                }
                if !isPro {
                    Button("Renew Pro to upload changes") { billingCoordinator.presentPaywall(reason: nil) }
                }
                recoveryOptions
            }
            if let message = vaultCoordinator.errorMessage {
                InlineErrorBannerView(message: message, style: .error, onDismiss: vaultCoordinator.clearError)
            }
        } header: {
            Text("Library")
        } footer: {
            if let explanation {
                Text(explanation)
            }
        }
        .disabled(changingSync || vaultCoordinator.isWorking)
    }

    private var explanation: String? {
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
        guard let syncCoordinator, !changingSync, !vaultCoordinator.isWorking else { return }
        vaultCoordinator.clearError()
        changingSync = true
        Task {
            defer { changingSync = false }
            if !enabled {
                await syncCoordinator.setLibrarySyncPaused(true, userID: userID)
            } else if vaultCoordinator.state.isUnlocked {
                await syncCoordinator.setLibrarySyncPaused(false, userID: userID)
                syncCoordinator.handleVaultUnlocked(userID: userID)
            } else if case .needsUnlock = vaultCoordinator.state {
                await syncCoordinator.setLibrarySyncPaused(false, userID: userID)
                await vaultCoordinator.retryKeychainUnlock(userID: userID, manual: true)
            } else if isPro {
                await vaultCoordinator.enableAutomaticSync(userID: userID)
            }
        }
    }
}
