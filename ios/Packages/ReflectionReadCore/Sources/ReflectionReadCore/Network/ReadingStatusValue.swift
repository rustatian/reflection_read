public enum ReadingStatusValue: String, Codable, Sendable, Equatable, CaseIterable {
    case unspecified
    case reading
    case read
    case wantToRead
}
