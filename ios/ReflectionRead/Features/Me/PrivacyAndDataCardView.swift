import ReflectionReadCore
import SwiftUI

struct PrivacyAndDataCardView: View {
    let hasAIConsent: Bool
    let isSavingConsent: Bool
    let speechSupportStatus: SpeechLocaleSupportStatus?
    @Binding var preferOnDeviceSpeech: Bool
    let onRequestAIConsent: () -> Void
    let onRevokeAIConsent: () -> Void

    @State private var confirmRevoke = false
    @State private var cloudAIToggle = false

    var body: some View {
        Section {
            Toggle("Cloud AI", isOn: $cloudAIToggle)
                .disabled(isSavingConsent)
                .onChange(of: hasAIConsent, initial: true) { _, enabled in
                    cloudAIToggle = enabled
                }
                .onChange(of: cloudAIToggle) { _, enabled in
                    guard enabled != hasAIConsent else { return }
                    cloudAIToggle = hasAIConsent
                    if enabled {
                        onRequestAIConsent()
                    } else {
                        confirmRevoke = true
                    }
                }
                .confirmationDialog("Turn off Cloud AI?", isPresented: $confirmRevoke, titleVisibility: .visible) {
                    Button("Turn off Cloud AI", role: .destructive, action: onRevokeAIConsent)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(
                        "Cloud AI will stop summarizing notes and processing requests. Your library sync setting stays the same."
                    )
                }
            if isSavingConsent {
                ProgressView("Updating Cloud AI…")
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text(
                hasAIConsent
                    ? "Cloud AI can summarize notes when you save or edit them."
                    : "Cloud AI is off. This setting does not affect library sync."
            )
        }

        Section {
            Toggle("Prefer on-device transcription", isOn: $preferOnDeviceSpeech)
        } header: {
            Text("Voice notes")
        } footer: {
            Text(
                speechSupportStatus?.caption
                    ?? LocalizedStringResource("Checking language support on this iPhone…")
            )
        }
    }
}
