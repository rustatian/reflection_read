import ReflectionReadCore
import SwiftUI

struct PrivacyAndDataCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let hasAIConsent: Bool
    let isSavingConsent: Bool
    let speechSupportStatus: SpeechLocaleSupportStatus?
    let isExportingData: Bool
    @Binding var aiConsentEnabled: Bool
    @Binding var preferOnDeviceSpeech: Bool
    let onExportData: () -> Void
    let onDeleteAccount: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            Text("Privacy & Data")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Toggle(isOn: $aiConsentEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cloud AI features")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        hasAIConsent
                            ? "Requests go ephemerally to EU Vertex AI without server storage or logging."
                            : "Off. Local-only mode. Your library and text notes remain available."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)
            .disabled(isSavingConsent)

            Toggle(isOn: $preferOnDeviceSpeech) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer on-device voice transcription")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        speechSupportStatus?.caption
                            ?? "0 MB app download via Apple SpeechAnalyzer for supported device languages."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)

            if isSavingConsent {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                    Text("Updating AI consent...")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }
            }

            Divider()
                .overlay(palette.border)

            Button(action: onExportData) {
                HStack(spacing: 10) {
                    if isExportingData {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                    }
                    Text(isExportingData ? "Preparing data export..." : "Export my data")
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isExportingData)

            Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44, alignment: .leading)

            Link("Terms of Use", destination: GDPRConsentPolicy.termsOfUseURL)
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44, alignment: .leading)

            Divider()
                .overlay(palette.border)

            Button("Delete account", role: .destructive, action: onDeleteAccount)
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.destructive)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
                .buttonStyle(.plain)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }
}
