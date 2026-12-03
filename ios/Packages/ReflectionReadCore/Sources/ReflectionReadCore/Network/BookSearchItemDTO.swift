import Foundation

public struct BookSearchItemDTO: Sendable, Equatable, Identifiable {
    public var id: String { catalogBookID }
    public let catalogBookID: String
    public let isbn13: String?
    public let isbn10: String?
    public let title: String
    public let author: String
    public let publishedYear: Int?
    public let pageCount: Int?
    public let coverURL: URL?
    public let suggestedSkills: [String]

    public init(
        catalogBookID: String,
        isbn13: String? = nil,
        isbn10: String? = nil,
        title: String,
        author: String,
        publishedYear: Int? = nil,
        pageCount: Int? = nil,
        coverURL: URL? = nil,
        suggestedSkills: [String] = []
    ) {
        self.catalogBookID = catalogBookID
        self.isbn13 = isbn13
        self.isbn10 = isbn10
        self.title = title
        self.author = author
        self.publishedYear = publishedYear
        self.pageCount = pageCount
        self.coverURL = coverURL
        self.suggestedSkills = suggestedSkills
    }
}
