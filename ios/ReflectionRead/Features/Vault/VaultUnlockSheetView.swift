import SwiftUI

struct VaultUnlockSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let userID: String
    @Bindable var coordinator: VaultCoordinator

    @State private var recoveryKeyInput = ""
    @State private var syncToICloudKeychain = false
    @FocusState private var isInputFocused: Bool

    private var canSubmit: Bool {
        !recoveryKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !coordinator.isWorking
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Image(systemName: "lock.open.fill")
                            .font(.title2)
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)

                        Text("Unlock your encryption vault")
                            .font(AppTypography.sectionTitle)
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(
                        "Enter your 56-character Recovery Key to restore access to your encrypted library and voice recordings on this device."
                    )
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Recovery Key")
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)

                        TextField("XXXX-XXXX-XXXX-...", text: $recoveryKeyInput, axis: .vertical)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .lineLimit(3...5)
                            .focused($isInputFocused)
                            .accessibilityLabel("Recovery Key")
                            .padding(14)
                            .editorialCard(cornerRadius: 14)
                    }

                    Toggle(isOn: $syncToICloudKeychain) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Sync key with iCloud Keychain")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textPrimary)
                            Text("Optional. Saves the unlocked key to iCloud Keychain for your other Apple devices.")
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
                        isInputFocused = false
                        Task {
                            let unlocked = await coordinator.unlockVault(
                                userID: userID,
                                recoveryKeyInput: recoveryKeyInput,
                                syncToICloud: syncToICloudKeychain
                            )
                            if unlocked {
                                dismiss()
                            }
                        }
                    } label: {
                        if coordinator.isWorking {
                            ProgressView()
                                .tint(palette.onAccent)
                                .accessibilityLabel("Unlocking vault")
                                .frame(maxWidth: .infinity)
                        } else {
                            Text("Unlock vault")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSubmit)
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Unlock Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") {
                        dismiss()
                    }
                    .disabled(coordinator.isWorking)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        isInputFocused = false
                    }
                }
            }
            .interactiveDismissDisabled(coordinator.isWorking)
        }
    }
}
