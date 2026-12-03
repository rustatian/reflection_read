import Foundation

public struct UpdateActionMutation: Codable, Sendable, Equatable {
    public let id: String
    public let text: String?
    public let isCompleted: Bool?
    public let completedAt: PatchValue<Date>
    public let isUserEdited: Bool?
    public let sortOrder: Int?

    public init(
        id: String,
        text: String? = nil,
        isCompleted: Bool? = nil,
        completedAt: PatchValue<Date> = .unchanged,
        isUserEdited: Bool? = nil,
        sortOrder: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        // Backend does not auto-set is_user_edited when text changes (backend/internal/library/reflections.go).
        self.isUserEdited = isUserEdited ?? (text != nil ? true : nil)
        self.sortOrder = sortOrder
    }

    public var updateMaskPaths: [String] {
        var paths: [String] = []
        if text != nil { paths.append("text") }
        if isCompleted != nil { paths.append("is_completed") }
        if completedAt != .unchanged { paths.append("completed_at") }
        if isUserEdited != nil { paths.append("is_user_edited") }
        if sortOrder != nil { paths.append("sort_order") }
        return paths
    }
}
