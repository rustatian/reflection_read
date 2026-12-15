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
        guard let stored = try tokenStore.loadTokens() else {
            throw .unauthenticated
        }

        if let failedAccessToken, stored.accessToken != failedAccessToken,
            !stored.isAccessTokenExpired(at: now(), leeway: refreshLeeway)
        {
            return stored.accessToken
        }

        if !forceRefresh && !stored.isAccessTokenExpired(at: now(), leeway: refreshLeeway) {
            return stored.accessToken
        }

        let refreshed = try await refreshSingleFlight(using: stored.refreshToken)
        return refreshed.tokens.accessToken
    }

    public func performAuthenticated<T: Sendable>(
        _ operation: @Sendable (String) async throws(AuthError) -> T
    ) async throws(AuthError) -> T {
        let accessToken = try await validAccessToken(forceRefresh: false)
        do {
            return try await operation(accessToken)
        } catch .unauthenticated {
            let refreshedToken = try await validAccessToken(
                forceRefresh: true,
                failedAccessToken: accessToken
            )
            return try await operation(refreshedToken)
        }
    }

    public func clearSession() throws(AuthError) {
        sessionGeneration &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        try tokenStore.clearTokens()
    }

    private func refreshSingleFlight(using refreshToken: String) async throws(AuthError) -> AuthSessionResult {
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
                let result = try await client.refreshSession(refreshToken: refreshToken)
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
