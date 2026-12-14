import ReflectionReadCore
import SwiftUI

struct EncryptionVaultCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let userID: String
    let isPro: Bool
    let vaultCoordinator: VaultCoordinator
    let billingCoordinator: BillingCoordinator
    @Binding var vaultICloudSyncEnabled: Bool

    private var isVaultUnavailable: Bool {
        if case .unavailable = vaultCoordinator.state {
            return true
        }
        return false
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: vaultCoordinator.state.isUnlocked ? "lock.shield.fill" : "lock.shield")
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Encryption Vault")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            switch vaultCoordinator.state {
            case .unknown:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                    Text("Checking encryption vault status...")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }

            case let .unavailable(message):
                InlineErrorBannerView(
                    message: message,
                    style: .error,
                    retryTitle: "Try Again",
                    onRetry: {
                        vaultCoordinator.startRefresh(userID: userID)
                    }
                )

            case .needsSetup:
                if isPro {
                    Text(
                        "Set up a client-side encryption key so only your devices can decrypt your synced library and voice recordings."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Button("Set up encryption vault") {
                        vaultCoordinator.presentSheet(.setup)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                } else {
                    Text(
                        "Your library stays private on this device. Upgrade to Pro for zero-knowledge E2EE cloud sync and 5 GB encrypted backup across devices."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Button("Upgrade to Pro") {
                        billingCoordinator.presentPaywall(
                            reason:
                                "Upgrade to Reflection Read Pro to enable end-to-end encrypted cloud sync and 5 GB media backup."
                        )
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }

            case .needsUnlock:
                Text("Your account has an encrypted vault. Enter your Recovery Key to unlock it on this device.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Unlock with Recovery Key") {
                    vaultCoordinator.presentSheet(.unlock)
                }
                .buttonStyle(PrimaryButtonStyle())

            case let .unlocked(info, _):
                Text(
                    info.map { "Unlocked on this device (Recovery Key v\($0.recoveryKeyVersion))." }
                        ?? "Unlocked on this device."
                )
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

                if !isPro {
                    Text(
                        "Cloud sync uploads are paused until you renew Pro. Your existing encrypted backup remains readable."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.accent)
                    .fixedSize(horizontal: false, vertical: true)

                    Button("Renew Pro") {
                        billingCoordinator.presentPaywall(
                            reason: "Renew Reflection Read Pro to resume encrypted cloud sync uploads."
                        )
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }

                Toggle(isOn: $vaultICloudSyncEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iCloud Keychain key sync")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                        Text("Syncs your vault key across your Apple devices.")
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(palette.accent)

                Divider()
                    .overlay(palette.border)

                Button {
                    if isPro {
                        vaultCoordinator.presentSheet(.rotate)
                    } else {
                        billingCoordinator.presentPaywall(
                            reason: "Renew Reflection Read Pro to rotate your Recovery Key."
                        )
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                        Text("Rotate Recovery Key")
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }

            if let vaultNotice = vaultCoordinator.noticeMessage {
                InlineErrorBannerView(
                    message: vaultNotice,
                    style: .notice,
                    onDismiss: { vaultCoordinator.clearNotice() }
                )
            }

            if !isVaultUnavailable, let vaultError = vaultCoordinator.errorMessage {
                InlineErrorBannerView(
                    message: vaultError,
                    style: .error,
                    onDismiss: { vaultCoordinator.clearError() }
                )
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }
}
