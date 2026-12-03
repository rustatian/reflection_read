public protocol TokenStore: Sendable {
    func loadTokens() throws(AuthError) -> AuthTokens?
    func saveTokens(_ tokens: AuthTokens) throws(AuthError)
    func clearTokens() throws(AuthError)
}
