import SwiftUI

struct VaultSetupSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let userID: String
    @Bindable var coordinator: VaultCoordinator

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
            .navigationTitle(hasGeneratedKey ? "Save recovery code" : "Manual setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(hasGeneratedKey ? "Finish later" : "Not now") {
                        dismiss()
                    }
                    .disabled(coordinator.isWorking)
                }
            }
            .interactiveDismissDisabled(coordinator.isWorking)
            .onChange(of: coordinator.state) { _, state in
                switch state {
                case .unlocked, .needsUnlock:
                    dismiss()
                default:
                    break
                }
            }
        }
    }

    private func initialSetupContent(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Sync without iCloud Keychain")
                    .font(AppTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(
                "Save a recovery code to open your library on another device. Reflection Read cannot replace a lost code if you lose access to this iPhone."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            if let errorMessage = coordinator.errorMessage {
                InlineErrorBannerView(
                    message: errorMessage,
                    style: .error,
                    onDismiss: { coordinator.clearError() }
                )
            }

            Button {
                Task {
                    await coordinator.createVault(userID: userID, syncToICloud: false)
                }
            } label: {
                if coordinator.isWorking {
                    ProgressView()
                        .tint(palette.onAccent)
                        .accessibilityLabel("Creating recovery code")
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Create recovery code")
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
                Label("Store this code safely", systemImage: "exclamationmark.triangle.fill")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Text(
                    "Save this code outside this iPhone. You will need it if you sign out or replace your phone."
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
                Text("I saved my recovery code in a safe place.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(palette.accent)
            .padding(14)
            .editorialCard(cornerRadius: 14)

            Button("Start sync") {
                Task {
                    _ = await coordinator.confirmManualSetup(userID: userID)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!hasConfirmedBackup || coordinator.isWorking)
        }
    }
}
