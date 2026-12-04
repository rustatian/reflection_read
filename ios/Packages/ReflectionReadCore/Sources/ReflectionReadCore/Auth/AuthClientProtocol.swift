public protocol AuthClientProtocol: Sendable {
    func signInWithApple(
        idToken: String,
        authorizationCode: String,
        rawNonce: String,
        displayName: String?
    ) async throws(AuthError) -> AuthSessionResult

    func signInWithGoogle(
        idToken: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult

    func refreshSession(refreshToken: String) async throws(AuthError) -> AuthSessionResult
    func logout(accessToken: String, refreshToken: String) async throws(AuthError)
    func getMe(accessToken: String) async throws(AuthError) -> ReaderProfile
    func recordAIConsent(accessToken: String, consentVersion: String) async throws(AuthError) -> ReaderProfile
    func revokeAIConsent(accessToken: String) async throws(AuthError) -> ReaderProfile
}
