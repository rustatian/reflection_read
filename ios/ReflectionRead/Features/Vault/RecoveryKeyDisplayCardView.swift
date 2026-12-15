import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RecoveryKeyDisplayCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let recoveryKey: String

    @State private var copiedRecently = false

    private var formattedLines: [String] {
        let groups = recoveryKey.split(separator: "-").map(String.init)
        guard groups.count == 14 else {
            return [recoveryKey]
        }
        return [
            groups[0..<4].joined(separator: "-"),
            groups[4..<8].joined(separator: "-"),
            groups[8..<12].joined(separator: "-"),
            groups[12..<14].joined(separator: "-"),
        ]
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Your 256-bit Recovery Key")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(formattedLines, id: \.self) { line in
                    Text(line)
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .textSelection(.enabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Recovery Key")
            .accessibilityValue(recoveryKey)

            let actionLayout =
                dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))

            actionLayout {
                Button {
                    copyToLocalPasteboard()
                } label: {
                    Label(
                        copiedRecently ? "Copied (clears in 2 min)" : "Copy key",
                        systemImage: copiedRecently ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                ShareLink(
                    item:
                        "Reflection Read Recovery Key\n\(recoveryKey)\n\nStore this key in a password manager or printed copy. No one can recover your synced library without it.",
                    subject: Text("Reflection Read Recovery Key")
                ) {
                    Label("Save", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func copyToLocalPasteboard() {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: recoveryKey]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(120),
            ]
        )
        copiedRecently = true
    }
}
