import SwiftUI

struct AskMyNotesComposerBar: View {
    let palette: AppPalette
    let hasAIConsent: Bool
    let hasNotesWithText: Bool
    let isBusy: Bool
    let errorMessage: String?
    let canRetryLastQuestion: Bool
    let isInputFocused: FocusState<Bool>.Binding
    let onDismissError: () -> Void
    let onRetry: () -> Void
    let onSubmit: (String) -> Bool

    @State private var draftQuestion = ""

    private var canSubmit: Bool {
        hasAIConsent && hasNotesWithText && !isBusy
    }

    private var hasNonEmptyDraft: Bool {
        !draftQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        canSubmit && hasNonEmptyDraft
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    InlineErrorBannerView(
                        message: errorMessage,
                        style: .error,
                        onDismiss: onDismissError
                    )

                    if canRetryLastQuestion, !isBusy {
                        Button("Try again", action: onRetry)
                            .font(AppTypography.footnote.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                            .buttonStyle(.plain)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("Ask about your notes...", text: $draftQuestion, axis: .vertical)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1...4)
                    .focused(isInputFocused)
                    .disabled(!canSubmit)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .accessibilityLabel("Question about your notes")

                Button {
                    if onSubmit(draftQuestion) {
                        draftQuestion = ""
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                }
                .buttonStyle(AccentCircleIconButtonStyle(palette: palette))
                .disabled(!canSend)
                .accessibilityLabel("Send question")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.canvas)
    }
}

private struct AccentCircleIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let palette: AppPalette

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed && isEnabled
        let colors = palette.buttonColors(isEnabled: isEnabled, isPressed: isPressed)

        configuration.label
            .foregroundStyle(colors.foreground)
            .tint(colors.foreground)
            .frame(width: 44, height: 44)
            .background(colors.fill, in: Circle())
            .contentShape(.circle)
            .scaleEffect(isPressed && !reduceMotion ? 0.99 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isPressed)
    }
}
