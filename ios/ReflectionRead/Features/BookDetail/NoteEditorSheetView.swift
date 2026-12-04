import SwiftUI

struct NoteEditorSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let title: String
    let initialContent: String
    let saveButtonTitle: String
    let onSave: (String) async -> String?

    @State private var content: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var isEditorFocused: Bool

    init(
        title: String,
        initialContent: String = "",
        saveButtonTitle: String = "Save thought",
        onSave: @escaping (String) async -> String?
    ) {
        self.title = title
        self.initialContent = initialContent
        self.saveButtonTitle = saveButtonTitle
        self.onSave = onSave
        _content = State(initialValue: initialContent)
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Write your thought...", text: $content, axis: .vertical)
                        .font(AppTypography.body)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(6...14)
                        .focused($isEditorFocused)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .editorialCard(cornerRadius: 16)
                        .accessibilityLabel("Thought content")

                    if content.count > 15_000 {
                        Text("\(content.count) / \(WaveformPeakSampler.maxNoteContentLength) characters")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(content.count > WaveformPeakSampler.maxNoteContentLength ? palette.destructive : palette.textSecondary)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.destructive)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        isEditorFocused = false
                        Task {
                            await submit()
                        }
                    } label: {
                        if isSaving {
                            ProgressView()
                                .tint(palette.onAccent)
                                .accessibilityLabel("Saving thought")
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
        }
    }

    private func submit() async {
        errorMessage = nil
        let validated: String
        switch WaveformPeakSampler.validateNoteContent(content) {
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
