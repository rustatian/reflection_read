import Foundation
import ReflectionReadCore

actor FakeAuthClient: AuthClientProtocol {
    var refreshHandler: @Sendable (String) async throws(AuthError) -> AuthSessionResult
    private(set) var refreshCalls: [String] = []

    init(
        refreshHandler: @escaping @Sendable (String) async throws(AuthError) -> AuthSessionResult = { _ in
            throw .unauthenticated
        }
    ) {
        self.refreshHandler = refreshHandler
    }

    func signInWithApple(
        idToken: String,
        authorizationCode: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult {
        throw .unavailable("unused in test")
    }

    func signInWithGoogle(
        idToken: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult {
        throw .unavailable("unused in test")
    }

    func refreshSession(refreshToken: String) async throws(AuthError) -> AuthSessionResult {
        refreshCalls.append(refreshToken)
        return try await refreshHandler(refreshToken)
    }

    func logout(accessToken: String, refreshToken: String) async throws(AuthError) {}

    func getMe(accessToken: String) async throws(AuthError) -> ReaderProfile {
        throw .unauthenticated
    }

    func recordAIConsent(accessToken: String, consentVersion: String) async throws(AuthError) -> ReaderProfile {
        throw .unauthenticated
    }

    func revokeAIConsent(accessToken: String) async throws(AuthError) -> ReaderProfile {
        throw .unauthenticated
    }
}
