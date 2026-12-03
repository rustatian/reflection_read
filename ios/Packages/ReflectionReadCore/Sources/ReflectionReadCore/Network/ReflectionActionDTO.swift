import Foundation

public struct ReflectionActionDTO: Sendable, Equatable, Identifiable {
    public let id: String
    public let userBookID: String
    public let reflectionID: String?
    public let text: String
    public let isCompleted: Bool
    public let completedAt: Date?
    public let isUserEdited: Bool
    public let sortOrder: Int
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        id: String,
        userBookID: String,
        reflectionID: String? = nil,
        text: String,
        isCompleted: Bool = false,
        completedAt: Date? = nil,
        isUserEdited: Bool = false,
        sortOrder: Int = 0,
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.reflectionID = reflectionID
        self.text = text
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.isUserEdited = isUserEdited
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}
