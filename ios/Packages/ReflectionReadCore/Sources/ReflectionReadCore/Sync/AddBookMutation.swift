import Foundation

public struct AddBookMutation: Codable, Sendable, Equatable {
    public let id: String
    public let catalogBookID: String?
    public let title: String
    public let author: String
    public let publishedYear: Int?
    public let pageCount: Int?
    public let currentPage: Int
    public let status: ReadingStatusValue
    public let skills: [String]
    public let startedAt: Date?
    public let finishedAt: Date?

    public init(
        id: String,
        catalogBookID: String? = nil,
        title: String,
        author: String,
        publishedYear: Int? = nil,
        pageCount: Int? = nil,
        currentPage: Int = 0,
        status: ReadingStatusValue = .reading,
        skills: [String] = [],
        startedAt: Date? = nil,
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.catalogBookID = catalogBookID
        self.title = title
        self.author = author
        self.publishedYear = publishedYear
        self.pageCount = pageCount
        self.currentPage = currentPage
        self.status = status
        self.skills = skills
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}
