import Foundation

public struct InsightsTotalsDTO: Sendable, Equatable {
    public let books: Int
    public let pages: Int
    public let actionsCompleted: Int

    public init(books: Int = 0, pages: Int = 0, actionsCompleted: Int = 0) {
        self.books = books
        self.pages = pages
        self.actionsCompleted = actionsCompleted
    }
}

public struct ThemeShareDTO: Sendable, Equatable, Identifiable {
    public var id: String { skillID.isEmpty ? name.lowercased() : skillID }
    public let skillID: String
    public let name: String
    public let percentage: Int
    public let bookCount: Int

    public init(skillID: String, name: String, percentage: Int, bookCount: Int) {
        self.skillID = skillID
        self.name = name
        self.percentage = percentage
        self.bookCount = bookCount
    }
}

public struct TimelineEntryDTO: Sendable, Equatable, Identifiable {
    public var id: String { "\(year)-\(month)-\(userBookID)" }
    public let year: Int
    public let month: Int
    public let userBookID: String
    public let title: String
    public let author: String
    public let coverURL: URL?
    public let skills: [String]
    public let status: ReadingStatusValue
    public let finishedAt: Date?

    public init(
        year: Int,
        month: Int,
        userBookID: String,
        title: String,
        author: String,
        coverURL: URL? = nil,
        skills: [String] = [],
        status: ReadingStatusValue = .read,
        finishedAt: Date? = nil
    ) {
        self.year = year
        self.month = month
        self.userBookID = userBookID
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.skills = skills
        self.status = status
        self.finishedAt = finishedAt
    }
}

public struct InsightsOverviewDTO: Sendable, Equatable {
    public let period: InsightsPeriodValue
    public let year: Int
    public let totals: InsightsTotalsDTO
    public let themes: [ThemeShareDTO]
    public let timeline: [TimelineEntryDTO]
    public let snapshot: InsightSnapshotDTO?

    public init(
        period: InsightsPeriodValue,
        year: Int,
        totals: InsightsTotalsDTO = InsightsTotalsDTO(),
        themes: [ThemeShareDTO] = [],
        timeline: [TimelineEntryDTO] = [],
        snapshot: InsightSnapshotDTO? = nil
    ) {
        self.period = period
        self.year = year
        self.totals = totals
        self.themes = themes
        self.timeline = timeline
        self.snapshot = snapshot
    }
}

public struct RefreshInsightsResult: Sendable, Equatable {
    public let snapshot: InsightSnapshotDTO?
    public let queued: Bool

    public init(snapshot: InsightSnapshotDTO?, queued: Bool) {
        self.snapshot = snapshot
        self.queued = queued
    }
}
