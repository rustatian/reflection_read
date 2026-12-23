public enum ActionConfirmationState: String, Codable, Sendable, Equatable {
    case confirmed
    case needsReview = "needs_review"
}
