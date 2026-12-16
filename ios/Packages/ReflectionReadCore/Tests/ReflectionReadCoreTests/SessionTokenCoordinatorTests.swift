import Foundation
import ReflectionReadCore
import Synchronization
import Testing

struct SessionTokenCoordinatorTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private static func sampleProfile() -> ReaderProfile {
        ReaderProfile(id: "01950000-0000-7000-8000-000000000001")
    }

    @Test
    func returnsValidCachedTokenWithoutRefreshing() async throws {
        let tokens = AuthTokens(
            accessToken: "fresh-jwt",
            refreshToken: "refresh-token-valid-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(600)
        )
        let store = InMemoryTokenStore(initialTokens: tokens)
        let client = FakeAuthClient()
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let accessToken = try await coordinator.validAccessToken()
        #expect(accessToken == "fresh-jwt")
        #expect(await client.refreshCalls.isEmpty)
    }

    @Test
    func refreshesTokenWhenWithinExpiryLeewayAndPersistsRotation() async throws {
        let expiring = AuthTokens(
            accessToken: "expiring-jwt",
            refreshToken: "refresh-token-old-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(30)
        )
        let rotated = AuthTokens(
            accessToken: "rotated-jwt",
            refreshToken: "refresh-token-new-654321",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(900),
            userID: Self.sampleProfile().id
        )
        let store = InMemoryTokenStore(initialTokens: expiring)
        let client = FakeAuthClient(refreshHandler: { token in
            #expect(token == "refresh-token-old-123456")
            return AuthSessionResult(tokens: rotated, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow },
            refreshLeeway: 60
        )

        let accessToken = try await coordinator.validAccessToken()
        #expect(accessToken == "rotated-jwt")
        #expect(try store.loadTokens() == rotated)
        #expect(await client.refreshCalls == ["refresh-token-old-123456"])
    }

    @Test
    func rejectsARefreshForAnotherOwner() async throws {
        let expired = AuthTokens(
            accessToken: "expired",
            refreshToken: "old-refresh-token",
            accessTokenExpiresAt: Self.fixedNow,
            userID: "different-owner"
        )
        let store = InMemoryTokenStore(initialTokens: expired)
        let client = FakeAuthClient(refreshHandler: { _ in
            AuthSessionResult(tokens: expired, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(tokenStore: store, authClient: client, now: { Self.fixedNow })

        await #expect(throws: AuthError.unauthenticated) {
            try await coordinator.validatedProfile()
        }
        #expect(try store.loadTokens() == nil)
    }

    @Test
    func deduplicatesConcurrentRefreshesIntoSingleFlightRPC() async throws {
        let expiring = AuthTokens(
            accessToken: "stale-jwt",
            refreshToken: "refresh-token-shared-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(-10)
        )
        let rotated = AuthTokens(
            accessToken: "single-flight-jwt",
            refreshToken: "refresh-token-next-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(900)
        )
        let store = InMemoryTokenStore(initialTokens: expiring)
        let (startedStream, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let (releaseStream, releaseContinuation) = AsyncStream.makeStream(of: Void.self)

        let client = FakeAuthClient(refreshHandler: { _ in
            startedContinuation.yield()
            var iterator = releaseStream.makeAsyncIterator()
            _ = await iterator.next()
            return AuthSessionResult(tokens: rotated, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let firstTask = Task { try await coordinator.validAccessToken(forceRefresh: true) }
        var startedIterator = startedStream.makeAsyncIterator()
        _ = await startedIterator.next()

        let waiters = (0..<4).map { _ in
            Task { try await coordinator.validAccessToken(forceRefresh: true) }
        }
        await Task.yield()
        releaseContinuation.yield()
        releaseContinuation.finish()

        var returnedTokens: [String] = []
        returnedTokens.append(try await firstTask.value)
        for waiter in waiters {
            returnedTokens.append(try await waiter.value)
        }

        #expect(returnedTokens == Array(repeating: "single-flight-jwt", count: 5))
        #expect(await client.refreshCalls.count == 1)
    }

    @Test
    func clearSessionDuringInFlightRefreshDoesNotResurrectTokens() async throws {
        let initial = AuthTokens(
            accessToken: "expiring-jwt",
            refreshToken: "refresh-token-before-signout",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(-10)
        )
        let rotated = AuthTokens(
            accessToken: "stale-rotated-jwt",
            refreshToken: "stale-rotated-refresh",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(900)
        )
        let store = InMemoryTokenStore(initialTokens: initial)
        let (startedStream, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let (releaseStream, releaseContinuation) = AsyncStream.makeStream(of: Void.self)

        let client = FakeAuthClient(refreshHandler: { _ in
            startedContinuation.yield()
            var iterator = releaseStream.makeAsyncIterator()
            _ = await iterator.next()
            return AuthSessionResult(tokens: rotated, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let refreshTask = Task { try await coordinator.validAccessToken(forceRefresh: true) }
        var startedIterator = startedStream.makeAsyncIterator()
        _ = await startedIterator.next()

        try await coordinator.clearSession()
        releaseContinuation.yield()
        releaseContinuation.finish()

        let error = await #expect(throws: AuthError.self) {
            _ = try await refreshTask.value
        }

        #expect(error == .cancelled)
        #expect(try store.loadTokens() == nil)
    }

    @Test
    func retriesAuthenticatedOperationOnceAfterUnauthenticatedError() async throws {
        let initial = AuthTokens(
            accessToken: "server-revoked-jwt",
            refreshToken: "refresh-token-retry-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(600)
        )
        let rotated = AuthTokens(
            accessToken: "fresh-after-retry-jwt",
            refreshToken: "refresh-token-retry-next",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(900)
        )
        let store = InMemoryTokenStore(initialTokens: initial)
        let client = FakeAuthClient(refreshHandler: { _ in
            AuthSessionResult(tokens: rotated, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let seenTokens = Mutex<[String]>([])
        let result = try await coordinator.performAuthenticated { token throws(AuthError) in
            let attempt = seenTokens.withLock { list -> Int in
                list.append(token)
                return list.count
            }
            if attempt == 1 {
                throw .unauthenticated
            }
            return "ok:\(token)"
        }

        #expect(result == "ok:fresh-after-retry-jwt")
        #expect(seenTokens.withLock { $0 } == ["server-revoked-jwt", "fresh-after-retry-jwt"])
        #expect(await client.refreshCalls.count == 1)
    }

    @Test
    func sequentialUnauthenticatedRetriesReuseAlreadyRotatedToken() async throws {
        let initial = AuthTokens(
            accessToken: "old-jwt",
            refreshToken: "refresh-token-1",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(600)
        )
        let rotated = AuthTokens(
            accessToken: "new-jwt",
            refreshToken: "refresh-token-2",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(900)
        )
        let store = InMemoryTokenStore(initialTokens: initial)
        let client = FakeAuthClient(refreshHandler: { _ in
            AuthSessionResult(tokens: rotated, profile: Self.sampleProfile())
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let first = try await coordinator.validAccessToken(forceRefresh: true, failedAccessToken: "old-jwt")
        let second = try await coordinator.validAccessToken(forceRefresh: true, failedAccessToken: "old-jwt")

        #expect(first == "new-jwt")
        #expect(second == "new-jwt")
        #expect(await client.refreshCalls.count == 1)
    }

    @Test
    func clearsStoredTokensWhenRefreshIsRejectedAsUnauthenticated() async throws {
        let initial = AuthTokens(
            accessToken: "expired-jwt",
            refreshToken: "reused-refresh-token-123456",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(-5)
        )
        let store = InMemoryTokenStore(initialTokens: initial)
        let client = FakeAuthClient(refreshHandler: { _ throws(AuthError) in
            throw .unauthenticated
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let error = await #expect(throws: AuthError.self) {
            _ = try await coordinator.validAccessToken()
        }

        #expect(error == .unauthenticated)
        #expect(try store.loadTokens() == nil)
    }

    @Test
    func keepsStoredTokensWhenRefreshFailsTemporarilyOffline() async throws {
        let initial = AuthTokens(
            accessToken: "expired-jwt",
            refreshToken: "valid-refresh-token-offline",
            accessTokenExpiresAt: Self.fixedNow.addingTimeInterval(-5)
        )
        let store = InMemoryTokenStore(initialTokens: initial)
        let client = FakeAuthClient(refreshHandler: { _ throws(AuthError) in
            throw .unavailable("network offline")
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: store,
            authClient: client,
            now: { Self.fixedNow }
        )

        let error = await #expect(throws: AuthError.self) {
            _ = try await coordinator.validAccessToken()
        }

        #expect(error == .unavailable("network offline"))
        #expect(try store.loadTokens() == initial)
    }
}
