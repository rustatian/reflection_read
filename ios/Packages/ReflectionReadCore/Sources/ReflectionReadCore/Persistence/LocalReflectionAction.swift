import Foundation
import SwiftData

@Model
public final class LocalReflectionAction {
    #Unique<LocalReflectionAction>([\.id])
    #Index<LocalReflectionAction>([\.userBookID, \.sortOrder], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var reflectionID: String?
    public var text: String
    public var isCompleted: Bool
    public var completedAt: Date?
    public var isUserEdited: Bool
    public var confirmationStateRaw: String? = nil
    public var sortOrder: Int
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        reflectionID: String? = nil,
        text: String,
        isCompleted: Bool = false,
        completedAt: Date? = nil,
        isUserEdited: Bool = false,
        confirmationState: ActionConfirmationState? = nil,
        sortOrder: Int = 0,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.reflectionID = reflectionID
        self.text = text
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.isUserEdited = isUserEdited
        self.confirmationStateRaw = confirmationState?.rawValue
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var confirmationState: ActionConfirmationState {
        get {
            if let confirmationStateRaw,
                let parsed = ActionConfirmationState(rawValue: confirmationStateRaw)
            {
                return parsed
            }
            return (isUserEdited || isCompleted) ? .confirmed : .needsReview
        }
        set {
            confirmationStateRaw = newValue.rawValue
        }
    }
}
