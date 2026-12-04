import Foundation
import ReflectionReadCore

actor FakeAuthClient: AuthClientProtocol {
    var refreshHandler: @Sendable (String) async throws(AuthError) -> AuthSessionResult
    var getMeHandler: @Sendable (String) async throws(AuthError) -> ReaderProfile
    var recordConsentHandler: @Sendable (String, String) async throws(AuthError) -> ReaderProfile
    var revokeConsentHandler: @Sendable (String) async throws(AuthError) -> ReaderProfile
    var logoutHandler: @Sendable (String, String) async throws(AuthError) -> Void

    private(set) var refreshCalls: [String] = []
    private(set) var logoutCalls: [(accessToken: String, refreshToken: String)] = []

    init(
        refreshHandler: @escaping @Sendable (String) async throws(AuthError) -> AuthSessionResult = { _ in
            throw .unauthenticated
        },
        getMeHandler: @escaping @Sendable (String) async throws(AuthError) -> ReaderProfile = { _ in
            throw .unauthenticated
        },
        recordConsentHandler: @escaping @Sendable (String, String) async throws(AuthError) -> ReaderProfile = { _, _ in
            throw .unauthenticated
        },
        revokeConsentHandler: @escaping @Sendable (String) async throws(AuthError) -> ReaderProfile = { _ in
            throw .unauthenticated
        },
        logoutHandler: @escaping @Sendable (String, String) async throws(AuthError) -> Void = { _, _ in }
    ) {
        self.refreshHandler = refreshHandler
        self.getMeHandler = getMeHandler
        self.recordConsentHandler = recordConsentHandler
        self.revokeConsentHandler = revokeConsentHandler
        self.logoutHandler = logoutHandler
    }

    func signInWithApple(
        idToken: String,
        authorizationCode: String,
        rawNonce: String,
        displayName: String?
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

    func logout(accessToken: String, refreshToken: String) async throws(AuthError) {
        logoutCalls.append((accessToken: accessToken, refreshToken: refreshToken))
        try await logoutHandler(accessToken, refreshToken)
    }

    func getMe(accessToken: String) async throws(AuthError) -> ReaderProfile {
        try await getMeHandler(accessToken)
    }

    func recordAIConsent(accessToken: String, consentVersion: String) async throws(AuthError) -> ReaderProfile {
        try await recordConsentHandler(accessToken, consentVersion)
    }

    func revokeAIConsent(accessToken: String) async throws(AuthError) -> ReaderProfile {
        try await revokeConsentHandler(accessToken)
    }
}
