import Foundation

public struct UpdateActionMutation: Codable, Sendable, Equatable {
    public let id: String
    public let text: String?
    public let isCompleted: Bool?
    public let completedAt: PatchValue<Date>
    public let isUserEdited: Bool?
    public let confirmationState: ActionConfirmationState?
    public let sortOrder: Int?

    public init(
        id: String,
        text: String? = nil,
        isCompleted: Bool? = nil,
        completedAt: PatchValue<Date> = .unchanged,
        isUserEdited: Bool? = nil,
        confirmationState: ActionConfirmationState? = nil,
        sortOrder: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.isUserEdited = isUserEdited ?? (text != nil ? true : nil)
        self.confirmationState = confirmationState
        self.sortOrder = sortOrder
    }
}
