import SwiftUI

struct ThemeShareBarRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let theme: ThemeShare
    let maxPercentage: Int

    private var fillFraction: Double {
        let clamped = min(100, max(0, theme.percentage))
        let denom = max(1, maxPercentage)
        // Scale relative to top theme with a proportional floor for visual balance.
        return min(1.0, max(0.08, Double(clamped) / Double(max(denom, 40))))
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(theme.name)
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Text("\(theme.percentage)%")
                            .font(.system(.footnote, design: .default, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    }

                    ProportionalFillBarView(fraction: fillFraction, height: 8)
                }
            } else {
                HStack(spacing: 12) {
                    Text(theme.name)
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .frame(minWidth: 96, maxWidth: 132, alignment: .leading)

                    ProportionalFillBarView(fraction: fillFraction, height: 8)

                    Text("\(theme.percentage)%")
                        .font(.system(.footnote, design: .default, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(theme.name), \(theme.percentage) percent")
    }
}
