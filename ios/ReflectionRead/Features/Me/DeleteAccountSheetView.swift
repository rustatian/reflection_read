import StoreKit
import SwiftUI

struct DeleteAccountSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let isActivePro: Bool
    let isDeleting: Bool
    let onConfirmDelete: () async -> String?

    @State private var hasConfirmedDeletion = false
    @State private var showManageSubscriptions = false
    @State private var errorMessage: String?

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(palette.destructive)
                            .accessibilityHidden(true)

                        Text("Delete your account?")
                            .font(AppTypography.sectionTitle)
                            .foregroundStyle(palette.textPrimary)
                    }

                    Text(
                        "This permanently deletes your Reflection Read account, library books, text and voice notes, audio files, reflections, reading insights, and sessions from both our servers and this iPhone. This action cannot be undone."
                    )
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if isActivePro {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Active Pro subscription warning")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)

                            Text(
                                "Deleting your Reflection Read account does not cancel your Apple App Store subscription. Manage or cancel your subscription in App Store settings to avoid future renewals."
                            )
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                            Button("Manage subscription in App Store") {
                                showManageSubscriptions = true
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .editorialCard(cornerRadius: 16, background: palette.reflectionStuck)
                    }

                    Toggle(isOn: $hasConfirmedDeletion) {
                        Text("I understand all my data will be permanently deleted.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                    }
                    .tint(palette.destructive)
                    .padding(14)
                    .editorialCard(cornerRadius: 14)

                    if let errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            onDismiss: { self.errorMessage = nil }
                        )
                    }

                    Button {
                        Task {
                            errorMessage = nil
                            if let error = await onConfirmDelete() {
                                errorMessage = error
                            } else {
                                dismiss()
                            }
                        }
                    } label: {
                        if isDeleting {
                            ProgressView()
                                .tint(palette.onDestructive)
                                .accessibilityLabel("Deleting account")
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 52)
                        } else {
                            Text("Delete account permanently")
                                .font(.system(.headline, design: .default, weight: .semibold))
                                .foregroundStyle(palette.onDestructive)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 52)
                        }
                    }
                    .background(palette.destructive, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(!hasConfirmedDeletion || isDeleting)
                    .opacity(hasConfirmedDeletion && !isDeleting ? 1 : 0.45)
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Delete Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isDeleting)
                }
            }
            .manageSubscriptionsSheet(isPresented: $showManageSubscriptions)
            .sensoryFeedback(.error, trigger: errorMessage) { _, newValue in
                newValue != nil
            }
        }
    }
}
