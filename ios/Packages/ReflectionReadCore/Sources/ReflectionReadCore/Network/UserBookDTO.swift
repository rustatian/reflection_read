import Foundation

public struct UserBookDTO: Sendable, Equatable, Identifiable {
    public let id: String
    public let catalogBookID: String?
    public let title: String
    public let author: String
    public let publishedYear: Int?
    public let pageCount: Int?
    public let currentPage: Int
    public let progressPercent: Int
    public let status: ReadingStatusValue
    public let coverURL: URL?
    public let skills: [UserSkillInfo]
    public let notesCount: Int
    public let startedAt: Date?
    public let finishedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        id: String,
        catalogBookID: String? = nil,
        title: String,
        author: String,
        publishedYear: Int? = nil,
        pageCount: Int? = nil,
        currentPage: Int = 0,
        progressPercent: Int = 0,
        status: ReadingStatusValue = .reading,
        coverURL: URL? = nil,
        skills: [UserSkillInfo] = [],
        notesCount: Int = 0,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        createdAt: Date = .distantPast,
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.catalogBookID = catalogBookID
        self.title = title
        self.author = author
        self.publishedYear = publishedYear
        self.pageCount = pageCount
        self.currentPage = currentPage
        self.progressPercent = progressPercent
        self.status = status
        self.coverURL = coverURL
        self.skills = skills
        self.notesCount = notesCount
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}
