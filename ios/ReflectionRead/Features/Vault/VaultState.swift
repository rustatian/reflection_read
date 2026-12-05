import ReflectionReadCore

enum VaultState: Equatable, Sendable {
    case unknown
    case unavailable(String)
    case needsSetup
    case needsUnlock(UserVaultInfo)
    case unlocked(vault: UserVaultInfo?, isSyncedToICloud: Bool)

    var isUnlocked: Bool {
        if case .unlocked = self {
            return true
        }
        return false
    }

    var isSyncedToICloud: Bool {
        if case let .unlocked(_, synced) = self {
            return synced
        }
        return false
    }

    var vaultInfo: UserVaultInfo? {
        switch self {
        case let .needsUnlock(info):
            info
        case let .unlocked(info, _):
            info
        case .unknown, .unavailable, .needsSetup:
            nil
        }
    }
}
