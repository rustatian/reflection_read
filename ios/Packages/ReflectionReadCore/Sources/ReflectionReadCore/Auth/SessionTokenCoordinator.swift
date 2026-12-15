import Foundation

public actor SessionTokenCoordinator {
    private let tokenStore: any TokenStore
    private let authClient: any AuthClientProtocol
    private let now: @Sendable () -> Date
    private let refreshLeeway: TimeInterval
    private var sessionGeneration: UInt64 = 0
    private var inFlightRefreshToken: UInt64 = 0
    private var inFlightRefresh: (token: UInt64, task: Task<AuthSessionResult, Error>)?

    public init(
        tokenStore: any TokenStore,
        authClient: any AuthClientProtocol,
        now: @escaping @Sendable () -> Date = { Date() },
        refreshLeeway: TimeInterval = 60
    ) {
        self.tokenStore = tokenStore
        self.authClient = authClient
        self.now = now
        self.refreshLeeway = refreshLeeway
    }

    public func storeSession(_ tokens: AuthTokens) throws(AuthError) {
        sessionGeneration &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        try tokenStore.saveTokens(tokens)
    }

    public func currentTokens() throws(AuthError) -> AuthTokens? {
        try tokenStore.loadTokens()
    }

    public func validAccessToken(
        forceRefresh: Bool = false,
        failedAccessToken: String? = nil
    ) async throws(AuthError) -> String {
        try await validSession(forceRefresh: forceRefresh, failedAccessToken: failedAccessToken).accessToken
    }

    private func validSession(
        forceRefresh: Bool = false,
        failedAccessToken: String? = nil
    ) async throws(AuthError) -> (accessToken: String, refreshedProfile: ReaderProfile?) {
        guard let stored = try tokenStore.loadTokens() else {
            throw .unauthenticated
        }

        let alreadyRotated = failedAccessToken.map { stored.accessToken != $0 } ?? false
        if (!forceRefresh || alreadyRotated) && !stored.isAccessTokenExpired(at: now(), leeway: refreshLeeway) {
            return (stored.accessToken, nil)
        }

        let refreshed = try await refreshSingleFlight(using: stored)
        return (refreshed.tokens.accessToken, refreshed.profile)
    }

    public func validatedProfile() async throws(AuthError) -> ReaderProfile {
        let generation = sessionGeneration
        let profile = try await withValidSession { [authClient] token, refreshed throws(AuthError) in
            if let refreshed { return refreshed }
            return try await authClient.getMe(accessToken: token)
        }
        guard sessionGeneration == generation else { throw .cancelled }
        guard var stored = try tokenStore.loadTokens(),
            !profile.id.isEmpty, stored.userID == nil || stored.userID == profile.id
        else { throw .unauthenticated }
        if stored.userID == nil {
            stored.userID = profile.id
            try tokenStore.saveTokens(stored)
        }
        return profile
    }

    public func performAuthenticated<T: Sendable>(
        _ operation: @Sendable (String) async throws(AuthError) -> T
    ) async throws(AuthError) -> T {
        try await withValidSession { token, _ throws(AuthError) in
            try await operation(token)
        }
    }

    private func withValidSession<T: Sendable>(
        _ operation: @Sendable (String, ReaderProfile?) async throws(AuthError) -> T
    ) async throws(AuthError) -> T {
        let generation = sessionGeneration
        let session = try await validSession()
        do {
            return try await operation(session.accessToken, session.refreshedProfile)
        } catch .unauthenticated {
            guard sessionGeneration == generation else { throw .cancelled }
            let retry = try await validSession(forceRefresh: true, failedAccessToken: session.accessToken)
            return try await operation(retry.accessToken, retry.refreshedProfile)
        }
    }

    public func clearSession() throws(AuthError) {
        sessionGeneration &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        try tokenStore.clearTokens()
    }

    private func refreshSingleFlight(using stored: AuthTokens) async throws(AuthError) -> AuthSessionResult {
        if let existing = inFlightRefresh {
            return try await awaitRefreshTask(existing.task)
        }

        let generation = sessionGeneration
        inFlightRefreshToken &+= 1
        let token = inFlightRefreshToken
        let client = authClient
        let task = Task<AuthSessionResult, Error> {
            defer { self.clearInFlightIfMatching(token: token) }
            do {
                let result = try await client.refreshSession(refreshToken: stored.refreshToken)
                if let owner = stored.userID, owner != result.profile.id { throw AuthError.unauthenticated }
                try self.commitRefreshResult(result, generation: generation)
                return result
            } catch let authError as AuthError {
                self.handleRefreshFailure(authError, generation: generation)
                throw authError
            }
        }
        inFlightRefresh = (token: token, task: task)

        return try await awaitRefreshTask(task)
    }

    private func commitRefreshResult(_ result: AuthSessionResult, generation: UInt64) throws(AuthError) {
        guard !Task.isCancelled, sessionGeneration == generation else {
            throw .cancelled
        }
        try tokenStore.saveTokens(result.tokens)
    }

    private func handleRefreshFailure(_ error: AuthError, generation: UInt64) {
        guard !Task.isCancelled, sessionGeneration == generation, error == .unauthenticated else {
            return
        }
        try? tokenStore.clearTokens()
    }

    private func clearInFlightIfMatching(token: UInt64) {
        if inFlightRefresh?.token == token {
            inFlightRefresh = nil
        }
    }

    private func awaitRefreshTask(_ task: Task<AuthSessionResult, Error>) async throws(AuthError) -> AuthSessionResult {
        do {
            return try await task.value
        } catch let authError as AuthError {
            throw authError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Failed to refresh the session.")
        }
    }
}
