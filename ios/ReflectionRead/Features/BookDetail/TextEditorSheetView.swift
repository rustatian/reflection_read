import SwiftUI

struct TextEditorSheetView<ValidationError: LocalizedError>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.dismiss) private var dismiss

    let title: String
    let placeholder: String
    let accessibilityLabel: String
    let savingAccessibilityLabel: String
    let lineLimit: ClosedRange<Int>
    let characterLimit: Int?
    let characterCounterThreshold: Int
    let saveButtonTitle: String
    let validate: (String) -> Result<String, ValidationError>
    let onSave: (String) async -> String?

    @State private var text: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var isEditorFocused: Bool

    init(
        title: String,
        placeholder: String,
        accessibilityLabel: String,
        savingAccessibilityLabel: String,
        initialText: String = "",
        lineLimit: ClosedRange<Int>,
        characterLimit: Int? = nil,
        characterCounterThreshold: Int = 0,
        saveButtonTitle: String,
        validate: @escaping (String) -> Result<String, ValidationError>,
        onSave: @escaping (String) async -> String?
    ) {
        self.title = title
        self.placeholder = placeholder
        self.accessibilityLabel = accessibilityLabel
        self.savingAccessibilityLabel = savingAccessibilityLabel
        self.lineLimit = lineLimit
        self.characterLimit = characterLimit
        self.characterCounterThreshold = characterCounterThreshold
        self.saveButtonTitle = saveButtonTitle
        self.validate = validate
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let scalarCount = text.unicodeScalars.count

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .font(AppTypography.body)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(lineLimit)
                        .focused($isEditorFocused)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .editorialCard(cornerRadius: 16)
                        .accessibilityLabel(accessibilityLabel)

                    if let characterLimit, scalarCount > characterCounterThreshold {
                        Text("\(scalarCount) / \(characterLimit) characters")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(scalarCount > characterLimit ? palette.destructive : palette.textSecondary)
                    }

                    if let errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            onDismiss: { self.errorMessage = nil }
                        )
                    }

                    Button {
                        guard !isSaving else { return }
                        isEditorFocused = false
                        Task {
                            await submit()
                        }
                    } label: {
                        if isSaving {
                            ProgressView()
                                .tint(palette.onAccent)
                                .accessibilityLabel(savingAccessibilityLabel)
                        } else {
                            Text(saveButtonTitle)
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isSaving)
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        isEditorFocused = false
                    }
                }
            }
            .interactiveDismissDisabled(isSaving)
        }
    }

    private func submit() async {
        guard !isSaving else { return }
        errorMessage = nil
        let validated: String
        switch validate(text) {
        case let .success(trimmed):
            validated = trimmed
        case let .failure(error):
            errorMessage = error.localizedDescription
            return
        }

        isSaving = true
        let saveError = await onSave(validated)
        isSaving = false
        if let saveError {
            errorMessage = saveError
        } else {
            dismiss()
        }
    }
}
