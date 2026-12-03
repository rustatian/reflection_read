import SwiftUI

struct InsightsShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedPeriod: InsightsPeriodSelection = .year

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Reading Insights")
                        .font(AppTypography.screenTitle)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, 12)

                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(InsightsPeriodSelection.allCases) { period in
                                let isSelected = selectedPeriod == period
                                Button {
                                    selectedPeriod = period
                                } label: {
                                    Text(period.title)
                                        .font(.system(.subheadline, design: .default, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 44)
                                        .background {
                                            Capsule()
                                                .fill(isSelected ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.surfaceSecondary))
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                    }
                    .scrollIndicators(.hidden)

                    HStack(spacing: 0) {
                        InsightsMetricCell(systemImage: "book", value: "0", label: "Books")
                        Divider()
                            .frame(height: 44)
                            .overlay(palette.border)
                        InsightsMetricCell(systemImage: "chart.bar", value: "0", label: "Pages")
                        Divider()
                            .frame(height: 44)
                            .overlay(palette.border)
                        InsightsMetricCell(systemImage: "bolt", value: "0", label: "Actions")
                    }
                    .padding(.vertical, 18)
                    .editorialCard(cornerRadius: 20)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)
                            Text("Your key insight")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                        }

                        Text("As you add books and complete reflections, your reading themes, yearly timeline, and key insights appear here.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 20, background: palette.reflectionAha)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
        }
    }
}
