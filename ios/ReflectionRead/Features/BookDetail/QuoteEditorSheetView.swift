import SwiftUI

struct QuoteEditorSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.dismiss) private var dismiss

    private enum FocusedField: Hashable {
        case quote
        case location
        case note
    }

    let title: String
    let saveButtonTitle: String
    let onSave: (ValidatedQuoteInput) async -> String?

    @State private var text: String
    @State private var location: String
    @State private var note: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var focusedField: FocusedField?

    init(
        title: String,
        initialText: String = "",
        initialLocation: String = "",
        initialNote: String = "",
        saveButtonTitle: String = "Save quote",
        onSave: @escaping (ValidatedQuoteInput) async -> String?
    ) {
        self.title = title
        self.saveButtonTitle = saveButtonTitle
        self.onSave = onSave
        _text = State(initialValue: initialText)
        _location = State(initialValue: initialLocation)
        _note = State(initialValue: initialNote)
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Quote")
                            .font(AppTypography.footnote.weight(.medium))
                            .foregroundStyle(palette.textSecondary)

                        TextField("Enter a memorable line or passage...", text: $text, axis: .vertical)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(4...10)
                            .focused($focusedField, equals: .quote)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .editorialCard(cornerRadius: 16)
                            .accessibilityLabel("Quote text")

                        if text.count > 3_000 {
                            Text("\(text.count) / \(QuoteFormValidator.maxQuoteTextLength) characters")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(
                                    text.count > QuoteFormValidator.maxQuoteTextLength
                                        ? palette.destructive : palette.textSecondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Page or location (optional)")
                            .font(AppTypography.footnote.weight(.medium))
                            .foregroundStyle(palette.textSecondary)

                        TextField("p. 112 or Ch. 4", text: $location)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .focused($focusedField, equals: .location)
                            .padding(14)
                            .editorialCard(cornerRadius: 16)
                            .accessibilityLabel("Page or location")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Personal note (optional)")
                            .font(AppTypography.footnote.weight(.medium))
                            .foregroundStyle(palette.textSecondary)

                        TextField("Why did this passage stand out?", text: $note, axis: .vertical)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(3...8)
                            .focused($focusedField, equals: .note)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .editorialCard(cornerRadius: 16)
                            .accessibilityLabel("Personal note")
                    }

                    if let errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            onDismiss: { self.errorMessage = nil }
                        )
                    }

                    Button(action: startSubmit) {
                        if isSaving {
                            ProgressView()
                                .tint(palette.onAccent)
                                .accessibilityLabel("Saving quote")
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
                        focusedField = nil
                    }
                }
            }
            .interactiveDismissDisabled(isSaving)
        }
    }

    private func startSubmit() {
        guard !isSaving else { return }
        focusedField = nil
        errorMessage = nil

        let validated: ValidatedQuoteInput
        switch QuoteFormValidator.validate(text: text, location: location, note: note) {
        case let .success(clean):
            validated = clean
        case let .failure(error):
            errorMessage = error.localizedDescription
            return
        }

        isSaving = true
        Task {
            await saveValidated(validated)
        }
    }

    private func saveValidated(_ validated: ValidatedQuoteInput) async {
        let saveError = await onSave(validated)
        isSaving = false
        if let saveError {
            errorMessage = saveError
        } else {
            dismiss()
        }
    }
}
