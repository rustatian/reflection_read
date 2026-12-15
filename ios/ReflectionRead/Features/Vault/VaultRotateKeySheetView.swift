import SwiftUI

struct VaultRotateKeySheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let userID: String
    @Bindable var coordinator: VaultCoordinator

    @State private var hasConfirmedBackup = false

    private var hasNewKey: Bool {
        coordinator.pendingRecoveryKeyDisplay != nil
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let recoveryKey = coordinator.pendingRecoveryKeyDisplay {
                        rotatedConfirmationContent(recoveryKey: recoveryKey, palette: palette)
                    } else {
                        confirmRotationContent(palette: palette)
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(hasNewKey ? "New Recovery Key" : "Rotate Recovery Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !hasNewKey {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            dismiss()
                        }
                        .disabled(coordinator.isWorking)
                    }
                }
            }
            .interactiveDismissDisabled(coordinator.isWorking || (hasNewKey && !hasConfirmedBackup))
        }
    }

    private func confirmRotationContent(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Replace your Recovery Key?")
                    .font(AppTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(
                "This creates a new 256-bit Recovery Key and invalidates your previous Recovery Key right away. Your existing encrypted books and recordings stay unlocked on this device without re-uploading."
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
                    await coordinator.rotateRecoveryKey(userID: userID)
                }
            } label: {
                if coordinator.isWorking {
                    ProgressView()
                        .tint(palette.onAccent)
                        .accessibilityLabel("Generating new Recovery Key")
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Generate new Recovery Key")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(coordinator.isWorking)
        }
    }

    private func rotatedConfirmationContent(recoveryKey: String, palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            RecoveryKeyDisplayCardView(recoveryKey: recoveryKey)

            VStack(alignment: .leading, spacing: 8) {
                Label("Previous key invalidated", systemImage: "exclamationmark.triangle.fill")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Text("Your old Recovery Key no longer works. Save this new key before closing this screen.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .editorialCard(cornerRadius: 16, background: palette.reflectionStuck)

            Toggle(isOn: $hasConfirmedBackup) {
                Text("I saved my new Recovery Key in a safe place.")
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
