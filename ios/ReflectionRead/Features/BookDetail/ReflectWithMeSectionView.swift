import SwiftUI

struct ReflectWithMeSectionView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let canReflect: Bool
    let hasSavedAnswers: Bool
    let onStartReflect: () -> Void
    let onOpenMyAnswers: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(spacing: 4) {
            if canReflect {
                Button(action: onStartReflect) {
                    Label("Reflect with me", systemImage: "sparkles")
                }
                .buttonStyle(PrimaryButtonStyle())
            }

            if hasSavedAnswers {
                Button(action: onOpenMyAnswers) {
                    Label("My answers", systemImage: "clock.arrow.circlepath")
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
