import Foundation

public struct GenerateInsightInput: Sendable, Equatable {
    public let period: InsightsPeriodValue
    public let roleHeadline: String
    public let focusSkills: [String]
    public let booksRead: Int32
    public let pagesRead: Int32
    public let actionsCompleted: Int32
    public let themes: [StatelessThemeShareInput]
    public let recentBooks: [String]
    public let reflections: [StatelessPriorReflectionInput]

    public init(
        period: InsightsPeriodValue,
        roleHeadline: String = "",
        focusSkills: [String] = [],
        booksRead: Int32,
        pagesRead: Int32,
        actionsCompleted: Int32,
        themes: [StatelessThemeShareInput] = [],
        recentBooks: [String] = [],
        reflections: [StatelessPriorReflectionInput] = []
    ) {
        self.period = period
        self.roleHeadline = roleHeadline
        self.focusSkills = focusSkills
        self.booksRead = booksRead
        self.pagesRead = pagesRead
        self.actionsCompleted = actionsCompleted
        self.themes = themes
        self.recentBooks = recentBooks
        self.reflections = reflections
    }
}
