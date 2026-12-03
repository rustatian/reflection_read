public enum OutboxStatus: String, Codable, Sendable, Equatable {
    case pending
    case awaitingConsent
    case failedPermanent
}
