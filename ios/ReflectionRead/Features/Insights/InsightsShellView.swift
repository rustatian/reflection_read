import ReflectionReadCore
import SwiftData
import SwiftUI

struct InsightsBookFingerprint: Equatable {
    let id: String
    let statusRaw: String
    let pageCount: Int?
    let currentPage: Int
    let skillNames: [String]
    let startedAt: Date?
    let finishedAt: Date?
    let createdAt: Date
    let updatedAt: Date
    let deletedAt: Date?

    init(_ book: LocalBook) {
        id = book.id
        statusRaw = book.statusRaw
        pageCount = book.pageCount
        currentPage = book.currentPage
        skillNames = book.skillNames
        startedAt = book.startedAt
        finishedAt = book.finishedAt
        createdAt = book.createdAt
        updatedAt = book.updatedAt
        deletedAt = book.deletedAt
    }
}

struct InsightsActionFingerprint: Equatable {
    let id: String
    let userBookID: String
    let isCompleted: Bool
    let completedAt: Date?
    let updatedAt: Date
    let deletedAt: Date?

    init(_ action: LocalReflectionAction) {
        id = action.id
        userBookID = action.userBookID
        isCompleted = action.isCompleted
        completedAt = action.completedAt
        updatedAt = action.updatedAt
        deletedAt = action.deletedAt
    }
}

struct InsightsSnapshotFingerprint: Equatable {
    let id: String
    let periodRaw: String
    let statusRaw: String
    let keyInsight: String?
    let generatedAt: Date?
    let updatedAt: Date
    let deletedAt: Date?
    let syncSeq: Int64

    init(_ snapshot: LocalInsightSnapshot) {
        id = snapshot.id
        periodRaw = snapshot.periodRaw
        statusRaw = snapshot.statusRaw
        keyInsight = snapshot.keyInsight
        generatedAt = snapshot.generatedAt
        updatedAt = snapshot.updatedAt
        deletedAt = snapshot.deletedAt
        syncSeq = snapshot.syncSeq
    }
}

struct InsightsOverviewCacheKey: Equatable {
    let period: InsightsPeriodSelection
    let year: Int
    let books: [InsightsBookFingerprint]
    let actions: [InsightsActionFingerprint]
    let snapshot: InsightsSnapshotFingerprint?

    init(
        period: InsightsPeriodSelection,
        year: Int,
        books: [LocalBook],
        actions: [LocalReflectionAction],
        snapshot: LocalInsightSnapshot?
    ) {
        self.period = period
        self.year = year
        self.books = books.map(InsightsBookFingerprint.init)
        self.actions = actions.map(InsightsActionFingerprint.init)
        self.snapshot = snapshot.map(InsightsSnapshotFingerprint.init)
    }
}

@MainActor
final class InsightsOverviewCache {
    private var cachedKey: InsightsOverviewCacheKey?
    private var cachedOverview: InsightsOverviewDTO?

    func resolve(
        for key: InsightsOverviewCacheKey,
        compute: () -> InsightsOverviewDTO
    ) -> InsightsOverviewDTO {
        if cachedKey == key, let cachedOverview {
            return cachedOverview
        }
        let overview = compute()
        cachedKey = key
        cachedOverview = overview
        return overview
    }
}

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

    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var selectedPeriod: InsightsPeriodSelection = .year
    @State private var navigationPath: [InsightsRoute]
    @State private var isRefreshingInsight = false
    @State private var activeError: AppErrorPresentation?
    @State private var overviewCache = InsightsOverviewCache()

    #if DEBUG
    init(
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool = true,
        onRequestAIConsent: @escaping () -> Void = {},
        onUpgradeToPro: @escaping (String?) -> Void = { _ in },
        previewOpensTimeline: Bool = false
    ) {
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        _navigationPath = State(initialValue: previewOpensTimeline ? [.timeline] : [])
    }
    #else
    init(
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool = true,
        onRequestAIConsent: @escaping () -> Void = {},
        onUpgradeToPro: @escaping (String?) -> Void = { _ in }
    ) {
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        _navigationPath = State(initialValue: [])
    }
    #endif

    private var currentYear: Int {
        Calendar.current.component(.year, from: Date())
    }

    private var activeLocalSnapshot: LocalInsightSnapshot? {
        activeSnapshots.first { $0.period == selectedPeriod.apiPeriod }
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let year = currentYear
        let snapshot = activeLocalSnapshot
        let cacheKey = InsightsOverviewCacheKey(
            period: selectedPeriod,
            year: year,
            books: activeBooks,
            actions: activeActions,
            snapshot: snapshot
        )
        let overview = overviewCache.resolve(for: cacheKey) {
            InsightsLocalCalculator.compute(
                books: activeBooks,
                actions: activeActions,
                snapshot: snapshot,
                period: selectedPeriod.apiPeriod,
                year: year
            )
        }

        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Reading Insights")
                        .font(AppTypography.screenTitle)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, 12)

                    periodSelector(palette: palette)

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
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(for: InsightsRoute.self) { route in
                switch route {
                case .timeline:
                    ReadingTimelineView(syncCoordinator: syncCoordinator)
                }
            }
            .appErrorAlert($activeError, onUpgrade: onUpgradeToPro)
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
                    InlineErrorBannerView(
                        message: "Could not refresh your insight right now. Your reading totals stay up to date.",
                        style: .error,
                        retryTitle: "Try Again",
                        onRetry: {
                            Task {
                                await triggerInsightRefresh()
                            }
                        }
                    )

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

    private func triggerInsightRefresh() async {
        guard !isRefreshingInsight, let syncCoordinator else { return }
        if !hasAIConsent {
            onRequestAIConsent()
            return
        }

        activeError = nil
        isRefreshingInsight = true
        defer { isRefreshingInsight = false }

        do {
            _ = try await syncCoordinator.refreshInsights(period: selectedPeriod.apiPeriod)
        } catch .consentRequired {
            onRequestAIConsent()
        } catch let error where error.isMonthlyQuotaExceeded {
            onUpgradeToPro(AppErrorMapper.message(for: error, context: .generateInsight))
        } catch {
            guard !AppErrorMapper.isCancellation(error) else { return }
            activeError = AppErrorMapper.map(error, context: .generateInsight)
                .withRetry { await triggerInsightRefresh() }
        }
    }
}
