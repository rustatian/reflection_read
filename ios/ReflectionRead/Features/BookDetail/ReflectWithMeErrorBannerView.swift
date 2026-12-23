import SwiftUI

struct ReflectWithMeErrorBannerView: View {
    let error: ReflectWithMeSession.InlineErrorState
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onFollowUp: (ReflectWithMeSession.FollowUpAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InlineErrorBannerView(
                message: error.message,
                style: .error,
                onDismiss: onDismiss
            )

            if error.opensSettings {
                Button("Open Settings", action: onOpenSettings)
                    .buttonStyle(SecondaryButtonStyle())
            }

            if let followUp = error.followUp {
                Button(followUp == .requestAIConsent ? "Enable Cloud AI" : "Upgrade to Pro") {
                    onFollowUp(followUp)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }
}
