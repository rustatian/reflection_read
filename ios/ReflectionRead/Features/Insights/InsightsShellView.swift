import ReflectionReadCore
import SwiftData
import SwiftUI

enum InsightsRoute: Hashable {
    case timeline
}

struct InsightsShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Query(filter: #Predicate<LocalBook> { $0.deletedAt == nil })
    private var activeBooks: [LocalBook]

    @Query(filter: #Predicate<LocalReflectionAction> { $0.deletedAt == nil })
    private var activeActions: [LocalReflectionAction]

    @Query(
        filter: #Predicate<LocalInsightSnapshot> { $0.deletedAt == nil },
        sort: [SortDescriptor(\LocalInsightSnapshot.updatedAt, order: .reverse)]
    )
    private var activeSnapshots: [LocalInsightSnapshot]

    @Query private var syncStates: [LocalSyncState]

    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void

    @State private var selectedPeriod: InsightsPeriodSelection = .year
    @State private var navigationPath: [InsightsRoute]
    @State private var remoteByPeriod: [InsightsPeriodValue: InsightsOverviewDTO] = [:]
    @State private var isRefreshingInsight = false
    @State private var errorMessage: String?

    init(
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool = true,
        onRequestAIConsent: @escaping () -> Void = {},
        previewOpensTimeline: Bool = false
    ) {
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        #if DEBUG
        _navigationPath = State(initialValue: previewOpensTimeline ? [.timeline] : [])
        #else
        _navigationPath = State(initialValue: [])
        #endif
    }

    private var currentYear: Int {
        Calendar.current.component(.year, from: Date())
    }

    private var activeLocalSnapshot: LocalInsightSnapshot? {
        activeSnapshots.first { $0.period == selectedPeriod.apiPeriod }
    }

    private var preferLocalAnalytics: Bool {
        syncCoordinator == nil
            || (syncStates.first?.cursor ?? 0) > 0
            || (syncCoordinator?.pendingOutboxCount ?? 0) > 0
            || !activeBooks.isEmpty
            || !activeActions.isEmpty
    }

    private var displayedOverview: InsightsOverviewDTO {
        let local = InsightsLocalCalculator.compute(
            books: activeBooks,
            actions: activeActions,
            snapshot: activeLocalSnapshot,
            period: selectedPeriod.apiPeriod,
            year: currentYear
        )
        return InsightsLocalCalculator.merge(
            remote: remoteByPeriod[selectedPeriod.apiPeriod],
            local: local,
            preferLocalAnalytics: preferLocalAnalytics
        )
    }

    private var shouldPollInsight: Bool {
        guard hasAIConsent, let status = displayedOverview.snapshot?.status else { return false }
        return status == .queued || status == .processing
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let overview = displayedOverview

        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Reading Insights")
                        .font(AppTypography.screenTitle)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, 12)

                    periodSelector(palette: palette)

                    if let errorMessage {
                        Text(errorMessage)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.destructive)
                    }

                    summaryMetricsCard(totals: overview.totals, palette: palette)

                    themesSection(themes: overview.themes, palette: palette)

                    keyInsightCard(snapshot: overview.snapshot, palette: palette)

                    timelineLinkCard(palette: palette)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .refreshable {
                await syncCoordinator?.syncNow(ignoreBackoff: true)
                await loadRemoteInsights(for: selectedPeriod.apiPeriod)
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(for: InsightsRoute.self) { route in
                switch route {
                case .timeline:
                    ReadingTimelineView(syncCoordinator: syncCoordinator)
                }
            }
            .task(id: selectedPeriod) {
                await loadRemoteInsights(for: selectedPeriod.apiPeriod)
            }
            .task(id: shouldPollInsight) {
                guard shouldPollInsight else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(4))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    await loadRemoteInsights(for: selectedPeriod.apiPeriod)
                }
            }
        }
    }

    private func periodSelector(palette: AppPalette) -> some View {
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
    }

    private func summaryMetricsCard(totals: InsightsTotalsDTO, palette: AppPalette) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 14) {
                    InsightsMetricCell(
                        systemImage: "book",
                        value: totals.books.formatted(.number),
                        label: "Books"
                    )
                    Divider()
                        .overlay(palette.border)
                    InsightsMetricCell(
                        systemImage: "chart.bar",
                        value: totals.pages.formatted(.number),
                        label: "Pages"
                    )
                    Divider()
                        .overlay(palette.border)
                    InsightsMetricCell(
                        systemImage: "bolt",
                        value: totals.actionsCompleted.formatted(.number),
                        label: "Actions"
                    )
                }
                .padding(.horizontal, 16)
            } else {
                HStack(spacing: 0) {
                    InsightsMetricCell(
                        systemImage: "book",
                        value: totals.books.formatted(.number),
                        label: "Books"
                    )
                    Divider()
                        .frame(height: 44)
                        .overlay(palette.border)
                    InsightsMetricCell(
                        systemImage: "chart.bar",
                        value: totals.pages.formatted(.number),
                        label: "Pages"
                    )
                    Divider()
                        .frame(height: 44)
                        .overlay(palette.border)
                    InsightsMetricCell(
                        systemImage: "bolt",
                        value: totals.actionsCompleted.formatted(.number),
                        label: "Actions"
                    )
                }
            }
        }
        .padding(.vertical, 18)
        .editorialCard(cornerRadius: 20)
    }

    private func themesSection(themes: [ThemeShareDTO], palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("My reading themes")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            if themes.isEmpty {
                Text("Tag your books with skills to see which reading themes grow most over time.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let topThemes = Array(themes.prefix(5))
                let maxPct = topThemes.map(\.percentage).max() ?? 100
                VStack(spacing: 12) {
                    ForEach(topThemes) { theme in
                        ThemeShareBarRowView(theme: theme, maxPercentage: maxPct)
                    }
                }
                .padding(16)
                .editorialCard(cornerRadius: 18)
            }
        }
    }

    private func keyInsightCard(snapshot: InsightSnapshotDTO?, palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Your key insight")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                if hasAIConsent && syncCoordinator != nil {
                    Button {
                        Task {
                            await triggerInsightRefresh()
                        }
                    } label: {
                        if isRefreshingInsight {
                            ProgressView()
                                .controlSize(.small)
                                .tint(palette.accent)
                                .frame(minWidth: 44, minHeight: 44)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(palette.accent)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(.rect)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isRefreshingInsight)
                    .accessibilityLabel("Refresh key insight")
                }
            }

            if let snapshot, snapshot.status == .ready, let insight = snapshot.keyInsight, !insight.isEmpty {
                Text(insight)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if !hasAIConsent {
                    Button("Enable AI insights") {
                        onRequestAIConsent()
                    }
                    .font(.system(.footnote, design: .default, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                }
            } else if !hasAIConsent {
                Text("Enable AI consent to generate personalized key reading insights across your books and reflections.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Enable AI insights") {
                    onRequestAIConsent()
                }
                .font(.system(.footnote, design: .default, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(.rect)
                .buttonStyle(.plain)
            } else if let snapshot {
                switch snapshot.status {
                case .queued, .processing:
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                        Text("Synthesizing patterns across your recent books...")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)
                    }

                case .insufficientData:
                    Text("Record notes and generate a reflection on at least one book in this period to unlock a personalized key insight.")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                case .failed:
                    Text("Could not refresh your insight right now. Tap refresh to try again.")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.destructive)

                default:
                    Text("As you add books and complete reflections, your key reading insight appears here.")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("As you add books and complete reflections, your reading themes, yearly timeline, and key insights appear here.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20, background: palette.reflectionAha)
    }

    private func timelineLinkCard(palette: AppPalette) -> some View {
        Button {
            navigationPath.append(.timeline)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "calendar")
                    .font(.title3)
                    .foregroundStyle(palette.accent)
                    .frame(width: 40, height: 40)
                    .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("My Reading Timeline")
                        .font(AppTypography.cardTitle)
                        .foregroundStyle(palette.textPrimary)

                    Text("View your books month by month across each year.")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .editorialCard(cornerRadius: 18)
        }
        .buttonStyle(.plain)
    }

    private func loadRemoteInsights(for period: InsightsPeriodValue) async {
        guard let syncCoordinator else { return }
        do {
            let overview = try await syncCoordinator.fetchInsights(
                period: period,
                year: period == .year ? currentYear : nil
            )
            remoteByPeriod[period] = overview
            errorMessage = nil
        } catch .cancelled {
            return
        } catch {
            // Keep offline SwiftData metrics visible when network is unavailable.
            return
        }
    }

    private func triggerInsightRefresh() async {
        guard !isRefreshingInsight, let syncCoordinator else { return }
        if !hasAIConsent {
            onRequestAIConsent()
            return
        }

        errorMessage = nil
        isRefreshingInsight = true
        defer { isRefreshingInsight = false }

        do {
            let result = try await syncCoordinator.refreshInsights(period: selectedPeriod.apiPeriod)
            if let snapshot = result.snapshot {
                let existing = remoteByPeriod[selectedPeriod.apiPeriod]
                remoteByPeriod[selectedPeriod.apiPeriod] = InsightsOverviewDTO(
                    period: selectedPeriod.apiPeriod,
                    year: existing?.year ?? currentYear,
                    totals: existing?.totals ?? displayedOverview.totals,
                    themes: existing?.themes ?? displayedOverview.themes,
                    timeline: existing?.timeline ?? displayedOverview.timeline,
                    snapshot: snapshot
                )
            }
        } catch .consentRequired {
            onRequestAIConsent()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
