import SwiftUI

struct ActionEditorSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let title: String
    let initialText: String
    let saveButtonTitle: String
    let onSave: (String) async -> String?

    @State private var text: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(
        title: String,
        initialText: String = "",
        saveButtonTitle: String = "Save action",
        onSave: @escaping (String) async -> String?
    ) {
        self.title = title
        self.initialText = initialText
        self.saveButtonTitle = saveButtonTitle
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                TextField("Turn an insight into one concrete step...", text: $text, axis: .vertical)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(3...8)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .editorialCard(cornerRadius: 16)
                    .accessibilityLabel("Action text")

                if let errorMessage {
                    Text(errorMessage)
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.destructive)
                }

                Button {
                    Task {
                        await submit()
                    }
                } label: {
                    if isSaving {
                        ProgressView()
                            .tint(palette.onAccent)
                    } else {
                        Text(saveButtonTitle)
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isSaving)

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func submit() async {
        errorMessage = nil
        let validated: String
        switch ActionFormValidator.validate(text: text) {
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
