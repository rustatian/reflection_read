import ReflectionReadCore
import SwiftUI

struct ReflectionThemesCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let themes: [ReflectionTheme]
    let hasUsableNotes: Bool
    let onSelectTheme: (ReflectionTheme) -> Void

    @State private var isExpanded = false

    private var visibleThemes: ArraySlice<ReflectionTheme> {
        isExpanded ? themes[...] : themes.prefix(3)
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "heart")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.reflectionStayIcon)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                Text("What stayed with you")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            if themes.isEmpty {
                Text(
                    hasUsableNotes
                        ? "No clear topics from your notes yet. Add a few more thoughts or refresh reflection."
                        : "Record a voice thought or write a text note on the Notes tab first."
                )
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                let themesToShow = visibleThemes
                let firstThemeID = themesToShow.first?.id
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(themesToShow) { theme in
                        if theme.id != firstThemeID {
                            Divider()
                                .overlay(palette.border.opacity(0.6))
                        }

                        Button {
                            onSelectTheme(theme)
                        } label: {
                            HStack(spacing: 12) {
                                Text(theme.title)
                                    .font(AppTypography.subheadline)
                                    .foregroundStyle(palette.textPrimary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 8)

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .accessibilityHidden(true)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens a short AI reflection on this topic.")
                    }
                }

                if themes.count > 3 {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(isExpanded ? "Show less" : "Show all")
                                .font(.footnote.weight(.semibold))
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.reflectionStay)
    }
}
