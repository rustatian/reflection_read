public enum TranscriptionStatusValue: String, Codable, Sendable, Equatable, CaseIterable {
    case unspecified
    case pendingUpload
    case processing
    case ready
    case failed
}
