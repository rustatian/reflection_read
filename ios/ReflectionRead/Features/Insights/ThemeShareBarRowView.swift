import ReflectionReadCore
import SwiftUI

struct ThemeShareBarRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let theme: ThemeShareDTO
    let maxPercentage: Int

    private var fillFraction: Double {
        let clamped = min(100, max(0, theme.percentage))
        let denom = max(1, maxPercentage)
        // Scale relative to top theme while keeping proportional floor so bars match prototype balance.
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

                    ThemeBarFillLayout(fraction: fillFraction) {
                        Capsule()
                            .fill(palette.surfaceSecondary)

                        Capsule()
                            .fill(palette.accentGradient)
                    }
                    .frame(height: 8)
                }
            } else {
                HStack(spacing: 12) {
                    Text(theme.name)
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .frame(minWidth: 96, maxWidth: 132, alignment: .leading)

                    ThemeBarFillLayout(fraction: fillFraction) {
                        Capsule()
                            .fill(palette.surfaceSecondary)

                        Capsule()
                            .fill(palette.accentGradient)
                    }
                    .frame(height: 8)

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

private struct ThemeBarFillLayout: Layout {
    let fraction: Double

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        CGSize(width: proposal.width ?? 120, height: proposal.height ?? 8)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count >= 2 else { return }
        subviews[0].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
        let clamped = min(1, max(0, fraction))
        let fillWidth = clamped > 0 ? max(bounds.height, bounds.width * clamped) : 0
        subviews[1].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: fillWidth, height: bounds.height)
        )
    }
}
