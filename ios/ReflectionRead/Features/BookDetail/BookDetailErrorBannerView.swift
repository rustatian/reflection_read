import SwiftUI

struct BookDetailErrorBannerView: View {
    let message: String
    let opensSettings: Bool
    let followUpTitle: String?
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    var onFollowUp: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InlineErrorBannerView(
                message: message,
                style: .error,
                onDismiss: onDismiss
            )

            if opensSettings {
                Button("Open Settings", action: onOpenSettings)
                    .buttonStyle(SecondaryButtonStyle())
            }

            if let followUpTitle, let onFollowUp {
                Button(followUpTitle, action: onFollowUp)
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
    }
}
