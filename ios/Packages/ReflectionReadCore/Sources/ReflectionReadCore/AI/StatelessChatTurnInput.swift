import Foundation

public struct StatelessChatTurnInput: Sendable, Equatable {
    public let role: ChatRoleValue
    public let content: String

    public init(role: ChatRoleValue, content: String) {
        self.role = role
        self.content = content
    }
}
