import LocalAuthentication
import SwiftUI

struct RecoveryCodeSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let userID: String
    let coordinator: VaultCoordinator

    @State private var code: String?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let code {
                        RecoveryKeyDisplayCardView(recoveryKey: code)
                        Text(
                            "Save this code in a safe place outside this iPhone. Anyone with this code and access to your account can read your library."
                        )
                        .font(AppTypography.footnote)
                    } else if let message {
                        Text(message)
                    } else {
                        ProgressView("Checking your identity…")
                    }
                }
                .padding(20)
            }
            .navigationTitle("Recovery code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            do {
                let allowed = try await LAContext().evaluatePolicy(
                    .deviceOwnerAuthentication, localizedReason: "View your library recovery code."
                )
                guard allowed, !Task.isCancelled else {
                    dismiss()
                    return
                }
                let saved = await coordinator.recoveryCode(userID: userID)
                guard !Task.isCancelled else { return }
                code = saved
                message = coordinator.errorMessage ?? "The recovery code is unavailable."
            } catch {
                message = "Authenticate with your iPhone to view the recovery code."
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                code = nil
                dismiss()
            }
        }
    }
}
