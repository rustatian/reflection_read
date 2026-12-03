public enum EntitlementStatus: String, Sendable, Equatable {
    case unspecified
    case active
    case gracePeriod
    case expired
    case revoked
}
