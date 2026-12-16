public struct AuthSessionResult: Sendable, Equatable {
    public let tokens: AuthTokens
    public let profile: ReaderProfile

    public init(tokens: AuthTokens, profile: ReaderProfile) {
        var tokens = tokens
        tokens.userID = profile.id
        self.tokens = tokens
        self.profile = profile
    }
}
