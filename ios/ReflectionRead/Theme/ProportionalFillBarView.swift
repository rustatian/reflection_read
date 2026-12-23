import SwiftUI

struct ProportionalFillBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    let fraction: Double
    var height: CGFloat = 6

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        ProportionalFillLayout(fraction: fraction, defaultHeight: height) {
            Capsule()
                .fill(palette.surfaceSecondary)

            Capsule()
                .fill(palette.accentText)
        }
        .frame(height: height)
    }
}

private struct ProportionalFillLayout: Layout {
    let fraction: Double
    let defaultHeight: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        CGSize(width: proposal.width ?? 120, height: proposal.height ?? defaultHeight)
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
        let fillWidth: CGFloat = clamped > 0 ? max(bounds.height, bounds.width * clamped) : 0
        subviews[1].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: fillWidth, height: bounds.height)
        )
    }
}
