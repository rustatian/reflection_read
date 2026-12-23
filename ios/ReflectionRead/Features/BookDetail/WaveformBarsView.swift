import SwiftUI

struct WaveformBarsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    let peaks: [Float]
    var progress: Double = 0
    var activeColor: Color?
    var inactiveColor: Color?
    var barWidth: CGFloat = 2.5
    var barSpacing: CGFloat = 2.5
    var height: CGFloat = 24
    var onSeek: ((Double) -> Void)?

    @State private var containerWidth: CGFloat = 0

    private var displayPeaks: [Float] {
        peaks.isEmpty ? Self.defaultPlaceholderPeaks : peaks
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let playedColor = activeColor ?? palette.accentText
        let unplayedColor = inactiveColor ?? palette.textSecondary.opacity(0.45)
        let bars = displayPeaks
        let clampedProgress = min(1, max(0, progress))

        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(Array(bars.enumerated()), id: \.offset) { index, peak in
                let barFraction = bars.count > 1 ? Double(index) / Double(bars.count - 1) : 0
                let isPlayed = clampedProgress > 0 && barFraction <= clampedProgress
                let normalized = min(1.0, max(0.12, CGFloat(peak.isFinite ? peak : 0.12)))

                Capsule()
                    .fill(isPlayed ? playedColor : unplayedColor)
                    .frame(width: barWidth, height: max(4, height * normalized))
            }
        }
        .frame(minWidth: onSeek == nil ? nil : 44, minHeight: onSeek == nil ? height : max(44, height))
        .contentShape(.rect)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            containerWidth = width
        }
        .waveformSeekGesture(containerWidth: containerWidth, onSeek: onSeek)
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(onSeek == nil)
        .accessibilityLabel("Audio timeline")
        .accessibilityValue("\(Int((clampedProgress * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            guard let onSeek else { return }
            switch direction {
            case .increment:
                onSeek(min(1, clampedProgress + 0.1))
            case .decrement:
                onSeek(max(0, clampedProgress - 0.1))
            @unknown default:
                break
            }
        }
    }

    private static let defaultPlaceholderPeaks: [Float] = [
        0.25, 0.55, 0.35, 0.78, 0.45, 0.92, 0.62, 0.38, 0.70, 0.50,
        0.85, 0.42, 0.60, 0.30, 0.75, 0.95, 0.52, 0.40, 0.68, 0.32,
        0.58, 0.80, 0.46, 0.28,
    ]
}

extension View {
    @ViewBuilder
    fileprivate func waveformSeekGesture(
        containerWidth: CGFloat,
        onSeek: ((Double) -> Void)?
    ) -> some View {
        if let onSeek {
            gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        guard containerWidth > 0 else { return }
                        let fraction = min(1, max(0, Double(value.location.x / containerWidth)))
                        onSeek(fraction)
                    }
            )
        } else {
            self
        }
    }
}
