import Foundation
import ReflectionReadCore

enum InsightsLocalCalculator {
    static func compute(
        books: [LocalBook],
        actions: [LocalReflectionAction],
        snapshot: LocalInsightSnapshot?,
        period: InsightsPeriodValue,
        year: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> InsightsOverviewDTO {
        let activeBooks = books.filter { $0.deletedAt == nil }
        let activeBookIDs = Set(activeBooks.map(\.id))

        let finishedPeriodBooks = activeBooks.filter { book in
            guard book.status == .read else { return false }
            let bookDate = book.finishedAt ?? book.updatedAt
            return matchesPeriod(date: bookDate, period: period, year: year, now: now, calendar: calendar)
        }
        let totalPages = finishedPeriodBooks.reduce(0) { sum, book in
            sum + max(0, book.pageCount ?? book.currentPage)
        }

        let completedActionsCount = actions.count { action in
            guard action.deletedAt == nil, action.isCompleted, activeBookIDs.contains(action.userBookID) else {
                return false
            }
            let actionDate = action.completedAt ?? action.updatedAt
            return matchesPeriod(date: actionDate, period: period, year: year, now: now, calendar: calendar)
        }

        let engagedBooks = activeBooks.filter { $0.status == .read || $0.status == .reading }
        let periodEngagedBooks = engagedBooks.filter { book in
            matchesPeriod(date: timelineDate(for: book), period: period, year: year, now: now, calendar: calendar)
        }

        let themes = computeThemes(for: periodEngagedBooks)
        let timeline = computeTimeline(for: engagedBooks, year: year, calendar: calendar)

        let snapshotDTO: InsightSnapshotDTO? = snapshot.flatMap { local in
            guard local.deletedAt == nil else { return nil }
            return InsightSnapshotDTO(
                id: local.id,
                period: local.period,
                status: local.status,
                keyInsight: local.keyInsight,
                generatedAt: local.generatedAt,
                updatedAt: local.updatedAt,
                deletedAt: local.deletedAt,
                syncSeq: local.syncSeq
            )
        }

        return InsightsOverviewDTO(
            period: period,
            year: year,
            totals: InsightsTotalsDTO(
                books: finishedPeriodBooks.count,
                pages: totalPages,
                actionsCompleted: completedActionsCount
            ),
            themes: themes,
            timeline: timeline,
            snapshot: snapshotDTO
        )
    }

    static func merge(
        remote: InsightsOverviewDTO?,
        local: InsightsOverviewDTO,
        preferLocalAnalytics: Bool = true
    ) -> InsightsOverviewDTO {
        guard let remote else { return local }

        let mergedSnapshot: InsightSnapshotDTO?
        if let localSnap = local.snapshot, let remoteSnap = remote.snapshot {
            mergedSnapshot = localSnap.syncSeq > remoteSnap.syncSeq ? localSnap : remoteSnap
        } else {
            mergedSnapshot = remote.snapshot ?? local.snapshot
        }

        if !preferLocalAnalytics {
            return InsightsOverviewDTO(
                period: remote.period,
                year: remote.year,
                totals: remote.totals,
                themes: remote.themes,
                timeline: remote.timeline,
                snapshot: mergedSnapshot
            )
        }

        return InsightsOverviewDTO(
            period: local.period,
            year: local.year,
            totals: local.totals,
            themes: local.themes,
            timeline: local.timeline,
            snapshot: mergedSnapshot
        )
    }

    private static func timelineDate(for book: LocalBook) -> Date {
        if book.status == .read {
            return book.finishedAt ?? book.updatedAt
        }
        return book.startedAt ?? book.createdAt
    }

    private static func matchesPeriod(
        date: Date,
        period: InsightsPeriodValue,
        year: Int,
        now: Date,
        calendar: Calendar
    ) -> Bool {
        switch period {
        case .all, .unspecified:
            return true
        case .threeMonths:
            guard let cutoff = calendar.date(byAdding: .month, value: -3, to: now) else { return true }
            return date >= cutoff
        case .year:
            return calendar.component(.year, from: date) == year
        }
    }

    private static func computeThemes(for books: [LocalBook]) -> [ThemeShareDTO] {
        var countsByKey: [String: (name: String, count: Int)] = [:]
        var totalMentions = 0

        for book in books {
            var seenForBook: Set<String> = []
            for rawSkill in book.skillNames {
                let trimmed = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = trimmed.lowercased()
                guard seenForBook.insert(key).inserted else { continue }
                let existing = countsByKey[key]
                countsByKey[key] = (name: existing?.name ?? trimmed, count: (existing?.count ?? 0) + 1)
                totalMentions += 1
            }
        }

        guard totalMentions > 0 else { return [] }

        let entries = countsByKey.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }

        // Apply largest-remainder allocation so integer percentages sum to 100, matching backend InsightService.
        var percentages = [Int](repeating: 0, count: entries.count)
        var remainders: [(index: Int, remainder: Int, count: Int, lowerName: String)] = []
        var sumFloor = 0

        for (index, entry) in entries.enumerated() {
            let numerator = entry.count * 100
            let floorPct = numerator / totalMentions
            percentages[index] = floorPct
            sumFloor += floorPct
            remainders.append((index, numerator % totalMentions, entry.count, entry.name.lowercased()))
        }

        remainders.sort { lhs, rhs in
            if lhs.remainder != rhs.remainder { return lhs.remainder > rhs.remainder }
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.lowerName < rhs.lowerName
        }

        let remaining = max(0, 100 - sumFloor)
        for i in 0..<min(remaining, remainders.count) {
            percentages[remainders[i].index] += 1
        }

        let shares = entries.enumerated().map { index, entry in
            ThemeShareDTO(
                skillID: entry.name.lowercased(),
                name: entry.name,
                percentage: percentages[index],
                bookCount: entry.count
            )
        }

        return shares.sorted { lhs, rhs in
            if lhs.percentage != rhs.percentage { return lhs.percentage > rhs.percentage }
            if lhs.bookCount != rhs.bookCount { return lhs.bookCount > rhs.bookCount }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    private static func computeTimeline(
        for books: [LocalBook],
        year: Int,
        calendar: Calendar
    ) -> [TimelineEntryDTO] {
        let matching = books.compactMap { book -> (date: Date, entry: TimelineEntryDTO)? in
            let date = timelineDate(for: book)
            guard calendar.component(.year, from: date) == year else { return nil }
            let month = calendar.component(.month, from: date)
            let entry = TimelineEntryDTO(
                year: year,
                month: month,
                userBookID: book.id,
                title: book.title,
                author: book.author,
                coverURL: book.coverURL,
                skills: book.skillNames,
                status: book.status,
                finishedAt: book.finishedAt
            )
            return (date, entry)
        }

        return matching
            .sorted { lhs, rhs in
                if lhs.date != rhs.date {
                    return lhs.date > rhs.date
                }
                return lhs.entry.userBookID > rhs.entry.userBookID
            }
            .map(\.entry)
    }
}
