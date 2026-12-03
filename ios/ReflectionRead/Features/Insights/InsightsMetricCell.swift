import SwiftUI

struct InsightsMetricCell: View {
    @Environment(\.colorScheme) private var colorScheme
    let systemImage: String
    let value: String
    let label: LocalizedStringResource

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.subheadline)
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(value)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text(label)
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
