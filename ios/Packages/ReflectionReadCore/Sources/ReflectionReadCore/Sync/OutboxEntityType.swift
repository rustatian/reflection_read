public enum OutboxEntityType: String, Codable, Sendable, Equatable {
    case book
    case note
    case action
    case profile
}
