import ReflectionReadCore
import SwiftUI

struct ReflectWithMeEditorView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    @Binding var answerText: String
    let usedVoiceDictation: Bool
    let isSaving: Bool
    let isReadOnly: Bool
    let canSave: Bool
    let onRecord: () -> Void
    let onSave: () -> Void

    @FocusState private var isAnswerFocused: Bool

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let trimmedScalarCount = ReflectAnswerValidator.trimmedScalarCount(answerText)
        let controlsDisabled = isSaving || isReadOnly

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(
                    "My answer",
                    systemImage: usedVoiceDictation ? "mic" : "square.and.pencil"
                )
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.textPrimary)

                Spacer()

                if isAnswerFocused {
                    Button("Done") {
                        isAnswerFocused = false
                    }
                    .font(.system(.footnote, design: .default, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                }

                Button {
                    isAnswerFocused = false
                    onRecord()
                } label: {
                    Label("Record", systemImage: "mic")
                        .font(.system(.footnote, design: .default, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(controlsDisabled)
            }

            TextField("Write what came to mind...", text: $answerText, axis: .vertical)
                .font(AppTypography.body)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(5...12)
                .focused($isAnswerFocused)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .editorialCard(cornerRadius: 16)
                .accessibilityLabel("My answer")
                .disabled(controlsDisabled)

            if trimmedScalarCount >= ReflectAnswerValidator.answerWarningThreshold {
                Text("\(trimmedScalarCount) / \(ReflectAnswerValidator.maxAnswerScalars) characters")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(
                        trimmedScalarCount > ReflectAnswerValidator.maxAnswerScalars
                            ? palette.destructive
                            : palette.textSecondary
                    )
            }

            Button {
                isAnswerFocused = false
                onSave()
            } label: {
                if isSaving {
                    ProgressView()
                        .accessibilityLabel("Saving answer")
                } else {
                    Label("Save answer", systemImage: "checkmark")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!canSave)
        }
    }
}
