import SwiftUI

struct EncryptionVaultCardView: View {
    @Environment(\.colorScheme) private var colorScheme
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
        let palette = AppPalette.forColorScheme(colorScheme)
        VStack(alignment: .leading, spacing: 12) {
            switch vaultCoordinator.state {
            case .unknown:
                ProgressView("Checking library sync…")
            case let .unavailable(message):
                InlineErrorBannerView(
                    message: message, style: .error, retryTitle: "Try again",
                    onRetry: { Task { await vaultCoordinator.retryUnavailableVault(userID: userID) } }
                )
            case .needsSetup where !isPro:
                Label("Sync library", systemImage: "lock.shield")
                    .font(AppTypography.cardTitle)
                Text(
                    "Your library stays on this iPhone. Pro lets you sync it across devices with end-to-end encryption."
                )
                Button("Upgrade to Pro") { billingCoordinator.presentPaywall(reason: nil) }
                    .buttonStyle(SecondaryButtonStyle())
            default:
                Toggle(isOn: syncSelection) {
                    Label("Sync library", systemImage: "lock.shield")
                        .font(AppTypography.cardTitle)
                }
                .tint(palette.accent)
                Text(explanation)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if changingSync || vaultCoordinator.isWorking {
                    ProgressView("Updating sync…")
                }
                if !isPro {
                    Text("Renew Pro to upload changes. You can still restore saved content.")
                    Button("Renew Pro") { billingCoordinator.presentPaywall(reason: nil) }
                        .buttonStyle(SecondaryButtonStyle())
                }
                recoveryOptions
            }
            if let message = vaultCoordinator.noticeMessage {
                InlineErrorBannerView(message: message, style: .notice, onDismiss: vaultCoordinator.clearNotice)
            }
            if let message = vaultCoordinator.errorMessage {
                InlineErrorBannerView(message: message, style: .error, onDismiss: vaultCoordinator.clearError)
            }
        }
        .disabled(changingSync || vaultCoordinator.isWorking)
        .font(AppTypography.footnote)
        .foregroundStyle(palette.textPrimary)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }

    private var explanation: String {
        switch vaultCoordinator.state {
        case .needsSetup:
            return
                "Reflection Read encrypts your library before upload. This option uses iCloud Keychain to unlock it on your other Apple devices."
        case .needsUnlock where syncIsOn:
            return "Waiting for iCloud Keychain. You can keep reading saved books while you wait."
        case .unlocked where syncIsOn:
            return "Your library uses end-to-end encryption. Turn off sync to pause transfers on this iPhone."
        default:
            return "Sync is off on this iPhone. Your saved library and cloud copy stay in place."
        }
    }

    @ViewBuilder
    private var recoveryOptions: some View {
        switch vaultCoordinator.state {
        case .needsSetup:
            if vaultCoordinator.hasPendingSetup {
                Text("Setup is incomplete. Turn on sync to continue or choose manual setup.")
            }
            Button("Set up without iCloud Keychain") { vaultCoordinator.presentSheet(.setup) }
        case .needsUnlock:
            if syncIsOn {
                Button("Try again") { changeSync(true) }
                Button("Use recovery code") { vaultCoordinator.presentSheet(.unlock) }
            }
            showRecoveryCodeButton
        case .unlocked:
            DisclosureGroup("Recovery options") {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        "Keep a copy of your recovery code outside this iPhone. If you lose the code and access to all devices with your key, Reflection Read cannot restore your library."
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    showRecoveryCodeButton
                    if isPro {
                        Button("Replace recovery code") { vaultCoordinator.presentSheet(.rotate) }
                    }
                }
                .padding(.top, 8)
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
        vaultCoordinator.clearNotice()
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
                if !(await vaultCoordinator.retryKeychainUnlock(userID: userID)) {
                    vaultCoordinator.noticeMessage = "Check that iCloud Keychain is on, or use your recovery code."
                }
            } else if isPro {
                await vaultCoordinator.enableAutomaticSync(userID: userID)
            }
        }
    }
}
