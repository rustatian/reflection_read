import Foundation
import SwiftData

@Model
public final class LocalBook {
    #Unique<LocalBook>([\.id])
    #Index<LocalBook>([\.statusRaw, \.updatedAt], [\.deletedAt])

    public var id: String
    public var catalogBookID: String?
    public var title: String
    public var author: String
    public var publishedYear: Int?
    public var pageCount: Int?
    public var currentPage: Int
    public var progressPercent: Int
    public var statusRaw: String
    public var coverURLString: String?
    public var customCoverLocalPath: String?
    public var customCoverBlobID: String? = nil
    public var skillNames: [String]
    public var notesCount: Int
    public var startedAt: Date?
    public var finishedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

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
        coverURLString: String? = nil,
        customCoverLocalPath: String? = nil,
        customCoverBlobID: String? = nil,
        skillNames: [String] = [],
        notesCount: Int = 0,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.catalogBookID = catalogBookID
        self.title = title
        self.author = author
        self.publishedYear = publishedYear
        self.pageCount = pageCount
        self.currentPage = currentPage
        self.progressPercent = progressPercent
        self.statusRaw = status.rawValue
        self.coverURLString = coverURLString
        self.customCoverLocalPath = customCoverLocalPath
        self.customCoverBlobID = customCoverBlobID
        self.skillNames = skillNames
        self.notesCount = notesCount
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var status: ReadingStatusValue {
        get { ReadingStatusValue(rawValue: statusRaw) ?? .unspecified }
        set { statusRaw = newValue.rawValue }
    }

    public var coverURL: URL? {
        coverURLString.flatMap(URL.init(string:))
    }
}
