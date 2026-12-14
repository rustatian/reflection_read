import SwiftUI

struct SkillTagsEditorView: View {
    @Environment(\.colorScheme) private var colorScheme

    let skills: [String]
    var addButtonTitle: String = "Add"
    let placeholder: String
    var textFieldAccessibilityLabel: String? = nil
    @Binding var isAdding: Bool
    @Binding var newSkillText: String
    var isInputFocused: FocusState<Bool>.Binding? = nil
    var errorMessage: String? = nil
    var onDismissError: (() -> Void)? = nil
    var onToggleAdding: ((Bool) -> Void)? = nil
    let onRemove: (String) -> Void
    let onSubmit: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 10) {
            FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(skills, id: \.self) { skill in
                    RemovableSkillChipView(title: skill) {
                        onRemove(skill)
                    }
                }

                Button {
                    isAdding.toggle()
                    onToggleAdding?(isAdding)
                } label: {
                    Label(addButtonTitle, systemImage: "plus")
                        .font(AppTypography.chip)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(minHeight: 44)
                        .background {
                            Capsule()
                                .fill(palette.surface)
                                .stroke(palette.border, lineWidth: 1)
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
            }

            if isAdding {
                HStack(spacing: 8) {
                    skillTextField(palette: palette)

                    Button("Add", action: onSubmit)
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                        .foregroundStyle(palette.onAccent)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(palette.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .buttonStyle(.plain)
                }

                if let errorMessage {
                    InlineErrorBannerView(
                        message: errorMessage,
                        style: .error,
                        onDismiss: onDismissError
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func skillTextField(palette: AppPalette) -> some View {
        let baseField = TextField(placeholder, text: $newSkillText)
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textPrimary)
            .submitLabel(.done)
            .onSubmit(onSubmit)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .editorialCard(cornerRadius: 12)

        if let isInputFocused, let label = textFieldAccessibilityLabel {
            baseField
                .focused(isInputFocused)
                .accessibilityLabel(label)
        } else if let isInputFocused {
            baseField.focused(isInputFocused)
        } else if let label = textFieldAccessibilityLabel {
            baseField.accessibilityLabel(label)
        } else {
            baseField
        }
    }
}
