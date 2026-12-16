import LocalAuthentication
import SwiftUI

struct RecoveryCodeSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let userID: String
    let coordinator: VaultCoordinator

    @State private var code: String?
    @State private var errorMessage: String?
    @State private var loadTrigger = 0

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let code {
                        if scenePhase == .active {
                            RecoveryKeyDisplayCardView(recoveryKey: code)
                            Text(
                                "Save this code in a safe place outside this iPhone. Anyone with this code and access to your account can read your library."
                            )
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if let errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            retryTitle: "Try again",
                            onRetry: { loadTrigger += 1 }
                        )
                    } else {
                        ProgressView("Checking your identity…")
                            .tint(palette.accent)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 24)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas)
            .navigationTitle("Recovery code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(coordinator.isWorking)
                }
            }
            .interactiveDismissDisabled(coordinator.isWorking)
        }
        .task(id: loadTrigger) {
            await loadRecoveryCode()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                code = nil
                dismiss()
            }
        }
    }

    private func loadRecoveryCode() async {
        errorMessage = nil
        do {
            let allowed = try await LAContext().evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: String(localized: "View your library recovery code.")
            )
            guard !Task.isCancelled else { return }
            guard allowed else {
                dismiss()
                return
            }
        } catch let error as LAError
            where error.code == .userCancel || error.code == .appCancel || error.code == .systemCancel
        {
            guard !Task.isCancelled else { return }
            dismiss()
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = String(localized: "Authenticate with your iPhone to view the recovery code.")
            return
        }

        let saved = await coordinator.recoveryCode(userID: userID)
        guard !Task.isCancelled else { return }
        if let saved {
            code = saved
            errorMessage = nil
        } else {
            errorMessage = coordinator.errorMessage ?? String(localized: "The recovery code is unavailable.")
            coordinator.clearError()
        }
    }
}
