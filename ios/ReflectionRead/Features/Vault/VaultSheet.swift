enum VaultSheet: String, Identifiable, Sendable {
    case setup
    case unlock
    case recoveryCode
    case rotate

    var id: String { rawValue }
}
