public enum OutboxEntityType: String, Codable, Sendable, Equatable {
    case book
    case note
    case quote
    case reflection
    case action
    case insightSnapshot = "insight_snapshot"
    case profile
    case skill
    case blob
}
