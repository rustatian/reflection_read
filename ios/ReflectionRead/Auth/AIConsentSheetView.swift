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
                    Text("Privacy")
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
                    Text("Allow Cloud AI?")
                        .font(AppTypography.sectionTitle)
                        .foregroundStyle(palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)

                    Text(
                        "Reflection Read sends relevant text or audio to Google Vertex AI in the EU. Cloud AI can transcribe voice notes, answer questions about your notes, suggest skills, and generate reflections and insights."
                    )
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    ConsentPointRow(
                        systemImage: "text.alignleft",
                        title: "Automatic summaries",
                        detail:
                            "When you save or edit a note, the app can send the text for an automatic summary. This includes voice transcripts."
                    )

                    Divider()
                        .overlay(palette.border)

                    ConsentPointRow(
                        systemImage: "lock.shield",
                        title: "How Cloud AI uses your data",
                        detail:
                            "Our AI service processes your content in memory. It does not store or log the content. Google does not use it to train public AI models."
                    )

                    Divider()
                        .overlay(palette.border)

                    ConsentPointRow(
                        systemImage: "hand.raised",
                        title: "Your choice",
                        detail:
                            "You can use your library without Cloud AI. Turn off Cloud AI at any time in Me. Your encrypted library sync setting stays the same."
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
                        Text("Allow Cloud AI")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(sessionStore.isSavingConsent)

                Button("Not now") {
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
