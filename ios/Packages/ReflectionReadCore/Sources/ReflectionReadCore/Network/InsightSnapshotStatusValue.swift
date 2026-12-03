public enum InsightSnapshotStatusValue: String, Codable, Sendable, Equatable, CaseIterable {
    case unspecified
    case queued
    case processing
    case ready
    case insufficientData
    case failed
}
