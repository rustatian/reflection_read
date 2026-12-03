public struct AuthSessionResult: Sendable, Equatable {
    public let tokens: AuthTokens
    public let profile: ReaderProfile

    public init(tokens: AuthTokens, profile: ReaderProfile) {
        self.tokens = tokens
        self.profile = profile
    }
}
