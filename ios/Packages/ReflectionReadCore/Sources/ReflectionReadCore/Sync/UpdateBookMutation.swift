import Foundation

public struct UpdateBookMutation: Codable, Sendable, Equatable {
    public let id: String
    public let title: String?
    public let author: String?
    public let publishedYear: PatchValue<Int>
    public let pageCount: PatchValue<Int>
    public let currentPage: Int?
    public let status: ReadingStatusValue?
    public let customCoverGCSKey: PatchValue<String>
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
        customCoverGCSKey: PatchValue<String> = .unchanged,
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
        self.customCoverGCSKey = customCoverGCSKey
        self.skills = skills
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    public var updateMaskPaths: [String] {
        var paths: [String] = []
        if title != nil { paths.append("title") }
        if author != nil { paths.append("author") }
        if publishedYear != .unchanged { paths.append("published_year") }
        if pageCount != .unchanged { paths.append("page_count") }
        if currentPage != nil { paths.append("current_page") }
        if status != nil { paths.append("status") }
        if customCoverGCSKey != .unchanged { paths.append("custom_cover_gcs_key") }
        if skills != nil { paths.append("skills") }
        if startedAt != .unchanged { paths.append("started_at") }
        if finishedAt != .unchanged { paths.append("finished_at") }
        return paths
    }
}
