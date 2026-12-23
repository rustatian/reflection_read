import SwiftUI

struct ReflectWithMeChoiceView: View {
    let isDisabled: Bool
    let onRecord: () -> Void
    let onType: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Button(action: onRecord) {
                Label("Record my answer", systemImage: "mic")
            }
            .buttonStyle(PrimaryButtonStyle())

            Button(action: onType) {
                Label("Type my answer", systemImage: "keyboard")
            }
            .buttonStyle(SecondaryButtonStyle())
        }
        .disabled(isDisabled)
    }
}
