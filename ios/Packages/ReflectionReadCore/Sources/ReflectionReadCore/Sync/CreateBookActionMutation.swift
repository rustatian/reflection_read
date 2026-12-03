public struct CreateBookActionMutation: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let reflectionID: String?
    public let text: String
    public let sortOrder: Int

    public init(
        id: String,
        userBookID: String,
        reflectionID: String? = nil,
        text: String,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.reflectionID = reflectionID
        self.text = text
        self.sortOrder = sortOrder
    }
}
