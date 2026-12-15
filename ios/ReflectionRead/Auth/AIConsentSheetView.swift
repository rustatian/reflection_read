import ReflectionReadCore
import SwiftUI

struct AIConsentSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let sessionStore: AuthSessionStore

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                    Text("Privacy & AI Consent")
                        .font(AppTypography.chip)
                        .foregroundStyle(palette.chipForeground)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    Capsule()
                        .fill(palette.chipBackground)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Allow AI voice transcription and reflections?")
                        .font(AppTypography.sectionTitle)
                        .foregroundStyle(palette.textPrimary)

                    Text(
                        "Your library stays private on your device, with end-to-end encrypted cloud sync on Pro. Reflection Read sends content to EU Vertex AI only when you ask to transcribe a voice thought, generate a book reflection, or refresh reading insights."
                    )
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    ConsentPointRow(
                        systemImage: "waveform",
                        title: "Ephemeral EU AI processing (Vertex AI Gemini)",
                        detail:
                            "Audio and note context are processed in RAM in the European Union without server storage, logging, or model training. You can also turn on optional on-device voice transcription in Me."
                    )

                    Divider()
                        .overlay(palette.border)

                    ConsentPointRow(
                        systemImage: "lock.shield",
                        title: "Encrypted library sync",
                        detail:
                            "If you turn on sync, this iPhone encrypts your library before upload. Reflection Read cannot read the encrypted copy. You can restore it with iCloud Keychain or your recovery code."
                    )

                    Divider()
                        .overlay(palette.border)

                    ConsentPointRow(
                        systemImage: "hand.raised",
                        title: "Always your choice (GDPR)",
                        detail:
                            "You can continue without cloud AI and still manage your library and text notes. You can allow or withdraw AI consent, export your data offline, or delete your account anytime in Me -> Privacy & Data."
                    )
                }
                .padding(16)
                .editorialCard(cornerRadius: 18)

                if let errorMessage = sessionStore.errorMessage {
                    InlineErrorBannerView(
                        message: errorMessage,
                        style: .error,
                        onDismiss: { sessionStore.clearError() }
                    )
                }

                let legalLayout =
                    dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 8))
                legalLayout {
                    Text("Consent version \(GDPRConsentPolicy.currentVersion).")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)

                    Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                        .font(.system(.footnote, design: .default, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .frame(minHeight: 44, alignment: .leading)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) {
                Button {
                    Task {
                        await sessionStore.acceptAIConsent()
                    }
                } label: {
                    if sessionStore.isSavingConsent {
                        ProgressView()
                            .tint(palette.onAccent)
                            .accessibilityLabel("Saving AI consent")
                    } else {
                        Text("Allow AI features")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(sessionStore.isSavingConsent)

                Button("Continue without AI") {
                    sessionStore.deferAIConsent()
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(sessionStore.isSavingConsent)
            }
            .padding(.horizontal, 22)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .background(palette.canvas.ignoresSafeArea())
    }
}
