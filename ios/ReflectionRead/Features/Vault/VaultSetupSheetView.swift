import SwiftUI

struct VaultSetupSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let userID: String
    @Bindable var coordinator: VaultCoordinator

    @State private var syncToICloudKeychain = false
    @State private var hasConfirmedBackup = false

    private var hasGeneratedKey: Bool {
        coordinator.pendingRecoveryKeyDisplay != nil
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let recoveryKey = coordinator.pendingRecoveryKeyDisplay {
                        backupConfirmationContent(recoveryKey: recoveryKey, palette: palette)
                    } else {
                        initialSetupContent(palette: palette)
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(hasGeneratedKey ? "Save Recovery Key" : "Encryption Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !hasGeneratedKey {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Not now") {
                            dismiss()
                        }
                        .disabled(coordinator.isWorking)
                    }
                }
            }
            .interactiveDismissDisabled(coordinator.isWorking || (hasGeneratedKey && !hasConfirmedBackup))
        }
    }

    private func initialSetupContent(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Protect your library with your own key")
                    .font(AppTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(
                "Your device creates a 256-bit encryption key for your books, notes, reflections, and voice recordings. Neither the developer nor cloud administrators can read your stored data."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $syncToICloudKeychain) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sync key with iCloud Keychain")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        "Optional. Lets your other Apple devices unlock automatically without re-entering your Recovery Key."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)
            .padding(16)
            .editorialCard(cornerRadius: 16)
            .disabled(coordinator.isWorking)

            if let errorMessage = coordinator.errorMessage {
                InlineErrorBannerView(
                    message: errorMessage,
                    style: .error,
                    onDismiss: { coordinator.clearError() }
                )
            }

            Button {
                Task {
                    await coordinator.createVault(userID: userID, syncToICloud: syncToICloudKeychain)
                }
            } label: {
                if coordinator.isWorking {
                    ProgressView()
                        .tint(palette.onAccent)
                        .accessibilityLabel("Creating encryption vault")
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Create encryption vault")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(coordinator.isWorking)
        }
    }

    private func backupConfirmationContent(recoveryKey: String, palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            RecoveryKeyDisplayCardView(recoveryKey: recoveryKey)

            VStack(alignment: .leading, spacing: 8) {
                Label("Store this key safely", systemImage: "exclamationmark.triangle.fill")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Text(
                    "This key is shown only once. No one can recover your synced library if you lose both your devices and this Recovery Key."
                )
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .editorialCard(cornerRadius: 16, background: palette.reflectionStuck)

            if let noticeMessage = coordinator.noticeMessage {
                InlineErrorBannerView(
                    message: noticeMessage,
                    style: .notice
                )
            }

            if let errorMessage = coordinator.errorMessage {
                InlineErrorBannerView(
                    message: errorMessage,
                    style: .error,
                    onDismiss: { coordinator.clearError() }
                )
            }

            Toggle(isOn: $hasConfirmedBackup) {
                Text("I saved my Recovery Key in a safe place.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(palette.accent)
            .padding(14)
            .editorialCard(cornerRadius: 14)

            Button("Done") {
                dismiss()
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!hasConfirmedBackup)
        }
    }
}
