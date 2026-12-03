public enum ReflectionStatusValue: String, Codable, Sendable, Equatable, CaseIterable {
    case unspecified
    case queued
    case processing
    case ready
    case failed
}
