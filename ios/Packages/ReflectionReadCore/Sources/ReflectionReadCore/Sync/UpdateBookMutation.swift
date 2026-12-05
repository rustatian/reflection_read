import Foundation

public struct UpdateBookMutation: Codable, Sendable, Equatable {
    public let id: String
    public let title: String?
    public let author: String?
    public let publishedYear: PatchValue<Int>
    public let pageCount: PatchValue<Int>
    public let currentPage: Int?
    public let status: ReadingStatusValue?
    public let skills: [String]?
    public let startedAt: PatchValue<Date>
    public let finishedAt: PatchValue<Date>

    public init(
        id: String,
        title: String? = nil,
        author: String? = nil,
        publishedYear: PatchValue<Int> = .unchanged,
        pageCount: PatchValue<Int> = .unchanged,
        currentPage: Int? = nil,
        status: ReadingStatusValue? = nil,
        skills: [String]? = nil,
        startedAt: PatchValue<Date> = .unchanged,
        finishedAt: PatchValue<Date> = .unchanged
    ) {
        self.id = id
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
