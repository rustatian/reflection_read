import SwiftUI

struct AskMyNotesRenameRequest: Equatable, Sendable {
    let target: AskMyNotesThreadTarget
    let initialTitle: String
}

private struct AskMyNotesRenameAlertModifier: ViewModifier {
    @Binding var item: AskMyNotesRenameRequest?
    let onSave: (AskMyNotesThreadTarget, String) -> Void

    @State private var draftTitle = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: item) { _, next in
                draftTitle = next?.initialTitle ?? ""
            }
            .alert("Rename Chat", item: $item) { request in
                TextField("Chat title", text: $draftTitle)
                    .textInputAutocapitalization(.sentences)
                Button("Save") {
                    let submittedTitle = draftTitle
                    draftTitle = ""
                    onSave(request.target, submittedTitle)
                }
                Button("Cancel", role: .cancel) {
                    draftTitle = ""
                }
            } message: { _ in
                Text("Enter a title for this chat.")
            }
    }
}

private struct AskMyNotesDeleteDialogModifier: ViewModifier {
    @Binding var item: AskMyNotesThreadTarget?
    let onConfirm: (AskMyNotesThreadTarget) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete Chat?",
            item: $item,
            titleVisibility: .visible
        ) { target in
            Button("Delete chat", role: .destructive) {
                onConfirm(target)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes this saved chat for this book. Your notes stay unchanged.")
        }
    }
}

extension View {
    func askMyNotesRenameAlert(
        item: Binding<AskMyNotesRenameRequest?>,
        onSave: @escaping (AskMyNotesThreadTarget, String) -> Void
    ) -> some View {
        modifier(AskMyNotesRenameAlertModifier(item: item, onSave: onSave))
    }

    func askMyNotesDeleteDialog(
        item: Binding<AskMyNotesThreadTarget?>,
        onConfirm: @escaping (AskMyNotesThreadTarget) -> Void
    ) -> some View {
        modifier(AskMyNotesDeleteDialogModifier(item: item, onConfirm: onConfirm))
    }
}
