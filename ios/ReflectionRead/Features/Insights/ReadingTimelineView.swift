import ReflectionReadCore
import SwiftData
import SwiftUI

struct ReadingTimelineView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @Query(
        filter: #Predicate<LocalBook> { $0.deletedAt == nil },
        sort: [SortDescriptor(\LocalBook.updatedAt, order: .reverse)]
    )
    private var activeBooks: [LocalBook]

    @Query private var syncStates: [LocalSyncState]

    let syncCoordinator: AppSyncCoordinator?

    @State private var selectedYear: Int
    @State private var remoteEntriesByYear: [Int: [TimelineEntryDTO]] = [:]
    @State private var loadingYear: Int?

    private static let monthSymbols = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    init(
        syncCoordinator: AppSyncCoordinator?,
        initialYear: Int = Calendar.current.component(.year, from: Date())
    ) {
        self.syncCoordinator = syncCoordinator
        _selectedYear = State(initialValue: initialYear)
    }

    private var currentYear: Int {
        Calendar.current.component(.year, from: Date())
    }

    private var isLoading: Bool {
        loadingYear == selectedYear
    }

    private var preferLocalAnalytics: Bool {
        syncCoordinator == nil
            || (syncStates.first?.cursor ?? 0) > 0
            || (syncCoordinator?.pendingOutboxCount ?? 0) > 0
            || !activeBooks.isEmpty
    }

    private var displayedEntries: [TimelineEntryDTO] {
        let localOverview = InsightsLocalCalculator.compute(
            books: activeBooks,
            actions: [],
            snapshot: nil,
            period: .year,
            year: selectedYear
        )
        if !preferLocalAnalytics, let remote = remoteEntriesByYear[selectedYear] {
            return remote
        }
        return localOverview.timeline
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Button("Back", systemImage: "arrow.left") {
                    dismiss()
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)

                Text("My Reading Timeline")
                    .font(AppTypography.screenTitle)
                    .foregroundStyle(palette.textPrimary)

                yearSelector(palette: palette)

                if displayedEntries.isEmpty {
                    emptyYearCard(palette: palette)
                } else {
                    timelineRows(palette: palette)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .toolbarVisibility(.hidden, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
        .task(id: selectedYear) {
            await loadRemoteTimeline(for: selectedYear)
        }
    }

    private func yearSelector(palette: AppPalette) -> some View {
        HStack(spacing: 16) {
            Spacer()

            Button("Previous year", systemImage: "chevron.left") {
                selectedYear -= 1
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(palette.textSecondary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Text(String(selectedYear))
                    .font(.system(.title3, design: .serif, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)

                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(palette.accent)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background {
                Capsule()
                    .fill(palette.surface)
                    .stroke(palette.border, lineWidth: 1)
            }

            Button("Next year", systemImage: "chevron.right") {
                if selectedYear < currentYear + 1 {
                    selectedYear += 1
                }
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(selectedYear < currentYear + 1 ? palette.textSecondary : palette.textSecondary.opacity(0.35))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .buttonStyle(.plain)
            .disabled(selectedYear >= currentYear + 1)

            Spacer()
        }
    }

    private func timelineRows(palette: AppPalette) -> some View {
        let entries = displayedEntries
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let isLast = index == entries.count - 1
                let monthLabel = (1...12).contains(entry.month) ? Self.monthSymbols[entry.month - 1] : ""
                let localBook = activeBooks.first(where: { $0.id == entry.userBookID })

                HStack(alignment: .top, spacing: 12) {
                    Text(monthLabel)
                        .font(.system(.subheadline, design: .default, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 34, alignment: .leading)
                        .padding(.top, 4)

                    VStack(spacing: 0) {
                        Circle()
                            .fill(palette.accent)
                            .frame(width: 10, height: 10)
                            .padding(.top, 8)

                        if !isLast {
                            Rectangle()
                                .fill(palette.border)
                                .frame(width: 1.5)
                                .frame(maxHeight: .infinity)
                                .padding(.top, 4)
                        }
                    }
                    .frame(width: 14)

                    HStack(alignment: .top, spacing: 12) {
                        BookCoverView(
                            title: entry.title,
                            author: entry.author,
                            localPath: localBook?.customCoverLocalPath,
                            remoteURL: entry.coverURL ?? localBook?.coverURL,
                            width: 48,
                            height: 70,
                            cornerRadius: 6
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title)
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(2)

                            Text(entry.author)
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)

                            if !entry.skills.isEmpty {
                                FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                    ForEach(entry.skills.prefix(4), id: \.self) { skill in
                                        SkillChipView(title: skill)
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .editorialCard(cornerRadius: 16)
                    .padding(.bottom, isLast ? 0 : 16)
                }
            }
        }
    }

    private func emptyYearCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No books recorded in \(String(selectedYear))")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Text("Books you start or finish in \(String(selectedYear)) appear along your yearly timeline.")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func loadRemoteTimeline(for year: Int) async {
        guard let syncCoordinator else { return }
        loadingYear = year
        defer {
            if loadingYear == year {
                loadingYear = nil
            }
        }

        do {
            let overview = try await syncCoordinator.fetchInsights(period: .year, year: year)
            guard !Task.isCancelled else { return }
            remoteEntriesByYear[year] = overview.timeline
        } catch {
            return
        }
    }
}
