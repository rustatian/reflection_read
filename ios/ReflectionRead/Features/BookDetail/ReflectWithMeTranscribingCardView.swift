import SwiftUI

struct ReflectWithMeTranscribingCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let onCancel: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ProgressView()
                    .tint(palette.accentText)
                Text("Transcribing your answer...")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textPrimary)
            }
            Button("Cancel", action: onCancel)
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.surfaceSecondary)
    }
}
