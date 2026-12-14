import Foundation
import ReflectionReadCore

struct InsightsTotals: Sendable, Equatable {
    let books: Int
    let pages: Int
    let actionsCompleted: Int
}

struct ThemeShare: Sendable, Equatable, Identifiable {
    var id: String { name.lowercased() }
    let name: String
    let percentage: Int
    let bookCount: Int
}

struct ReadingTimelineEntry: Sendable, Equatable, Identifiable {
    var id: String { "\(year)-\(month)-\(userBookID)" }
    let year: Int
    let month: Int
    let userBookID: String
    let title: String
    let author: String
    let coverURL: URL?
    let skills: [String]
    let status: ReadingStatusValue
    let finishedAt: Date?
}

struct InsightsSnapshotSummary: Sendable, Equatable {
    let status: InsightSnapshotStatusValue
    let keyInsight: String?
}

struct InsightsOverview: Sendable, Equatable {
    let period: InsightsPeriodValue
    let year: Int
    let totals: InsightsTotals
    let themes: [ThemeShare]
    let snapshot: InsightsSnapshotSummary?
}

enum InsightsLocalCalculator {
    static func compute(
        books: [LocalBook],
        actions: [LocalReflectionAction],
        snapshot: LocalInsightSnapshot?,
        period: InsightsPeriodValue,
        year: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> InsightsOverview {
        let activeBooks = books.filter { $0.deletedAt == nil }
        let activeBookIDs = Set(activeBooks.map(\.id))

        let finishedPeriodBooks = activeBooks.filter { book in
            guard book.status == .read else { return false }
            let bookDate = book.finishedAt ?? book.updatedAt
            return matchesPeriod(date: bookDate, period: period, year: year, now: now, calendar: calendar)
        }
        let totalPages = activeBooks.reduce(0) { sum, book in
            let pages = pagesRead(for: book)
            guard pages > 0 else { return sum }
            guard matchesPeriod(date: pagesDate(for: book), period: period, year: year, now: now, calendar: calendar)
            else {
                return sum
            }
            return sum + pages
        }

        let completedActionsCount = actions.count { action in
            guard action.deletedAt == nil, action.isCompleted, activeBookIDs.contains(action.userBookID) else {
                return false
            }
            let actionDate = action.completedAt ?? action.updatedAt
            return matchesPeriod(date: actionDate, period: period, year: year, now: now, calendar: calendar)
        }

        let periodEngagedBooks = activeBooks.filter { book in
            (book.status == .read || book.status == .reading)
                && matchesPeriod(
                    date: timelineDate(for: book), period: period, year: year, now: now, calendar: calendar)
        }

        let themes = computeThemes(for: periodEngagedBooks)

        let snapshotSummary: InsightsSnapshotSummary? = snapshot.flatMap { local in
            guard local.deletedAt == nil else { return nil }
            return InsightsSnapshotSummary(status: local.status, keyInsight: local.keyInsight)
        }

        return InsightsOverview(
            period: period,
            year: year,
            totals: InsightsTotals(
                books: finishedPeriodBooks.count,
                pages: totalPages,
                actionsCompleted: completedActionsCount
            ),
            themes: themes,
            snapshot: snapshotSummary
        )
    }

    static func timeline(
        books: [LocalBook],
        year: Int,
        calendar: Calendar = .current
    ) -> [ReadingTimelineEntry] {
        let matching = books.compactMap { book -> (date: Date, entry: ReadingTimelineEntry)? in
            guard book.deletedAt == nil, book.status == .read || book.status == .reading else { return nil }
            let date = timelineDate(for: book)
            guard calendar.component(.year, from: date) == year else { return nil }
            let month = calendar.component(.month, from: date)
            let entry = ReadingTimelineEntry(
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

        return
            matching
            .sorted { lhs, rhs in
                if lhs.date != rhs.date {
                    return lhs.date > rhs.date
                }
                return lhs.entry.userBookID > rhs.entry.userBookID
            }
            .map(\.entry)
    }

    private static func timelineDate(for book: LocalBook) -> Date {
        if book.status == .read {
            return book.finishedAt ?? book.updatedAt
        }
        return book.startedAt ?? book.createdAt
    }

    private static func pagesDate(for book: LocalBook) -> Date {
        if book.status == .read {
            return book.finishedAt ?? book.updatedAt
        }
        return book.updatedAt
    }

    private static func pagesRead(for book: LocalBook) -> Int {
        switch book.status {
        case .read:
            if let pageCount = book.pageCount, pageCount > 0 {
                return pageCount
            }
            return max(0, book.currentPage)
        case .reading:
            let current = max(0, book.currentPage)
            if let pageCount = book.pageCount, pageCount > 0 {
                return min(current, pageCount)
            }
            return current
        case .wantToRead, .unspecified:
            return 0
        }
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

    private static func computeThemes(for books: [LocalBook]) -> [ThemeShare] {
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

        // Largest-remainder allocation keeps integer percentages summing to 100.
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
            ThemeShare(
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
}
