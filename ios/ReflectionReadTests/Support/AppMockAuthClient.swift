import Foundation
import ReflectionReadCore

actor AppMockAuthClient: AuthClientProtocol {
    var appleHandler: @Sendable (String, String, String) async throws(AuthError) -> AuthSessionResult
    var googleHandler: @Sendable (String, String) async throws(AuthError) -> AuthSessionResult
    var refreshHandler: @Sendable (String) async throws(AuthError) -> AuthSessionResult
    var getMeHandler: @Sendable (String) async throws(AuthError) -> ReaderProfile
    var consentHandler: @Sendable (String, String) async throws(AuthError) -> ReaderProfile
    var revokeConsentHandler: @Sendable (String) async throws(AuthError) -> ReaderProfile

    private(set) var recordedConsentVersions: [String] = []
    private(set) var revokeConsentCallCount = 0
    var logoutHandler: (@Sendable () async -> Void)?
    private(set) var logoutRefreshTokens: [String] = []

    init(
        appleHandler: @escaping @Sendable (String, String, String) async throws(AuthError) -> AuthSessionResult = {
            _, _, _ throws(AuthError) in
            throw .unauthenticated
        },
        googleHandler: @escaping @Sendable (String, String) async throws(AuthError) -> AuthSessionResult = {
            _, _ throws(AuthError) in
            throw .unauthenticated
        },
        refreshHandler: @escaping @Sendable (String) async throws(AuthError) -> AuthSessionResult = {
            _ throws(AuthError) in
            throw .unauthenticated
        },
        getMeHandler: @escaping @Sendable (String) async throws(AuthError) -> ReaderProfile = { _ throws(AuthError) in
            throw .unauthenticated
        },
        consentHandler: @escaping @Sendable (String, String) async throws(AuthError) -> ReaderProfile = {
            _, _ throws(AuthError) in
            throw .unauthenticated
        },
        revokeConsentHandler: @escaping @Sendable (String) async throws(AuthError) -> ReaderProfile = {
            _ throws(AuthError) in
            throw .unauthenticated
        }
    ) {
        self.appleHandler = appleHandler
        self.googleHandler = googleHandler
        self.refreshHandler = refreshHandler
        self.getMeHandler = getMeHandler
        self.consentHandler = consentHandler
        self.revokeConsentHandler = revokeConsentHandler
    }

    func signInWithApple(
        idToken: String,
        authorizationCode: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult {
        try await appleHandler(idToken, authorizationCode, rawNonce)
    }

    func signInWithGoogle(
        idToken: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult {
        try await googleHandler(idToken, rawNonce)
    }

    func refreshSession(refreshToken: String) async throws(AuthError) -> AuthSessionResult {
        try await refreshHandler(refreshToken)
    }

    func pauseLogout(at gate: TestAsyncGate) {
        logoutHandler = { await gate.signalStartedAndWaitToResume() }
    }

    func logout(accessToken: String, refreshToken: String) async throws(AuthError) {
        logoutRefreshTokens.append(refreshToken)
        await logoutHandler?()
    }

    func getMe(accessToken: String) async throws(AuthError) -> ReaderProfile {
        try await getMeHandler(accessToken)
    }

    func recordAIConsent(accessToken: String, consentVersion: String) async throws(AuthError) -> ReaderProfile {
        recordedConsentVersions.append(consentVersion)
        return try await consentHandler(accessToken, consentVersion)
    }

    func revokeAIConsent(accessToken: String) async throws(AuthError) -> ReaderProfile {
        revokeConsentCallCount += 1
        return try await revokeConsentHandler(accessToken)
    }
}
