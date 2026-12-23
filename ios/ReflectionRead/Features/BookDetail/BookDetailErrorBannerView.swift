import SwiftUI

struct BookDetailErrorBannerView: View {
    let error: BookDetailInlineErrorState
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onFollowUp: (BookDetailFollowUpAction) -> Void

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
                Button(followUp.title) {
                    onFollowUp(followUp)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }
}
