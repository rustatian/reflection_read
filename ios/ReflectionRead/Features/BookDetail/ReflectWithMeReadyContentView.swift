import SwiftUI

struct ReflectWithMeReadyContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    @Bindable var session: ReflectWithMeSession
    let question: String
    let isReadOnly: Bool
    let onOpenSettings: () -> Void
    let onFollowUp: (ReflectWithMeSession.FollowUpAction) -> Void
    let onCancelDictation: () -> Void
    let onStartDictation: () -> Void
    let onStartTyping: () -> Void
    let onSave: () -> Void
    let onAnotherQuestion: () -> Void
    let onSkip: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 18) {
            Text(question)
                .font(AppTypography.sectionTitle)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = session.inlineError {
                BookDetailErrorBannerView(
                    message: error.message,
                    opensSettings: error.opensSettings,
                    followUpTitle: error.followUp.map {
                        $0 == .requestAIConsent ? "Enable Cloud AI" : "Upgrade to Pro"
                    },
                    onDismiss: { session.clearError() },
                    onOpenSettings: onOpenSettings,
                    onFollowUp: error.followUp.map { followUp in
                        { onFollowUp(followUp) }
                    }
                )
            }

            switch session.dictation.state {
            case .recording:
                ReflectWithMeRecordingCardView(
                    recorder: session.dictation.recorder,
                    isReadOnly: isReadOnly,
                    onStopAndTranscribe: { session.stopVoiceDictation(isReadOnly: isReadOnly) },
                    onCancelRecording: onCancelDictation
                )

            case .transcribing:
                ReflectWithMeTranscribingCardView(onCancel: onCancelDictation)

            case .idle:
                if session.isEditing || !session.answerText.isEmpty {
                    ReflectWithMeEditorView(
                        answerText: $session.answerText,
                        usedVoiceDictation: session.usedVoiceDictation,
                        isSaving: session.isSaving,
                        isReadOnly: isReadOnly,
                        canSave: session.canSaveAnswer(isReadOnly: isReadOnly),
                        onRecord: onStartDictation,
                        onSave: onSave
                    )
                } else {
                    ReflectWithMeChoiceView(
                        isDisabled: isReadOnly || session.isSaving,
                        onRecord: onStartDictation,
                        onType: onStartTyping
                    )
                }

                HStack {
                    Button(action: onAnotherQuestion) {
                        Label("Another question", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(.footnote, design: .default, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(isReadOnly)

                    Spacer()

                    Button(action: onSkip) {
                        Text("Skip")
                            .font(.system(.footnote, design: .default, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
                .disabled(session.isSaving)
            }
        }
    }
}
