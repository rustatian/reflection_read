import ReflectionReadCore
import SwiftUI

struct ReflectionThemeSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let theme: ReflectionTheme

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let explanation = theme.explanation.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "heart")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(palette.reflectionStayIcon)
                    .accessibilityHidden(true)

                Text(theme.title)
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button {
                    dismiss()
                } label: {
                    Label("Close", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceSecondary, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text("AI reflection based on your notes")
                    .font(AppTypography.chip)
            }
            .foregroundStyle(palette.aiBadgeForeground)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.aiBadgeBackground, in: .capsule)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(theme.headline)
                        .font(AppTypography.sectionTitle)
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !explanation.isEmpty {
                        Text(explanation)
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textSecondary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
