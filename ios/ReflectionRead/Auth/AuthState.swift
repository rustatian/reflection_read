import ReflectionReadCore

enum AuthState: Equatable, Sendable {
    case restoring
    case signedOut
    case signedIn(ReaderProfile)
}
