import Foundation
import ReflectionReadCore
import Synchronization
import Testing
@testable import ReflectionRead

@MainActor
struct AuthSessionStoreTests {
    nonisolated private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private static func makeTokens() -> AuthTokens {
        AuthTokens(
            accessToken: "jwt-access-valid",
            refreshToken: "refresh-token-valid-123456",
            accessTokenExpiresAt: fixedNow.addingTimeInterval(900)
        )
    }

    private static func makeProfile(consented: Bool) -> ReaderProfile {
        ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            aiConsentAt: consented ? fixedNow : nil
        )
    }

    @Test
    func restoresSignedOutWhenKeychainIsEmpty() async {
        let tokenStore = AppTestTokenStore()
        let client = AppMockAuthClient()
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let wiped = Mutex(false)
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            onClearLocalData: {
                wiped.withLock { $0 = true }
            }
        )

        await store.restoreSession()

        #expect(store.state == .signedOut)
        #expect(store.showAIConsentSheet == false)
        #expect(wiped.withLock { $0 } == true)
    }

    @Test
    func restoresSignedInAndPromptsConsentWhenUnconsented() async {
        let profile = Self.makeProfile(consented: false)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(getMeHandler: { accessToken in
            #expect(accessToken == "jwt-access-valid")
            return profile
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)

        await store.restoreSession()

        #expect(store.state == .signedIn(profile))
        #expect(store.showAIConsentSheet == true)
    }

    @Test
    func restoreClearsKeychainWhenUnauthenticated() async throws {
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(
            refreshHandler: { _ throws(AuthError) in throw .unauthenticated },
            getMeHandler: { _ throws(AuthError) in throw .unauthenticated }
        )
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let wiped = Mutex(false)
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            onClearLocalData: {
                wiped.withLock { $0 = true }
            }
        )

        await store.restoreSession()

        #expect(store.state == .signedOut)
        #expect(store.errorMessage == nil)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(wiped.withLock { $0 } == true)
    }

    @Test
    func restoreIgnoresCancellationWithoutSigningOutOrShowingError() async throws {
        let tokens = Self.makeTokens()
        let tokenStore = AppTestTokenStore(initialTokens: tokens)
        let client = AppMockAuthClient(getMeHandler: { _ throws(AuthError) in
            throw .cancelled
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)

        await store.restoreSession()

        #expect(store.state == .restoring)
        #expect(store.errorMessage == nil)
        #expect(try tokenStore.loadTokens() == tokens)
    }

    @Test
    func signsInWithApplePersistsTokensAndAllowsUnbundledConsentDeferral() async throws {
        let tokens = Self.makeTokens()
        let profile = Self.makeProfile(consented: false)
        let tokenStore = AppTestTokenStore()
        let client = AppMockAuthClient(appleHandler: { idToken, code, nonce in
            #expect(idToken == "apple-id-token")
            #expect(code == "apple-auth-code")
            #expect(nonce == "raw-nonce-123456")
            return AuthSessionResult(tokens: tokens, profile: profile)
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedOut
        )
        let seededName = Mutex<String?>(nil)
        store.onSeedInitialProfile = { userID, displayName in
            #expect(userID == profile.id)
            seededName.withLock { $0 = displayName }
        }

        await store.signInWithApple(
            AppleSignInPayload(
                idToken: "apple-id-token",
                authorizationCode: "apple-auth-code",
                rawNonce: "raw-nonce-123456",
                displayName: "Olga"
            )
        )

        #expect(try tokenStore.loadTokens() == tokens)
        #expect(seededName.withLock { $0 } == "Olga")
        #expect(store.state == .signedIn(profile))
        #expect(store.showAIConsentSheet == true)

        store.deferAIConsent()

        #expect(store.showAIConsentSheet == false)
        #expect(store.state == .signedIn(profile))
    }

    @Test
    func signsInWithGooglePersistsTokensWithoutPromptingWhenAlreadyConsented() async throws {
        let tokens = Self.makeTokens()
        let profile = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore()
        let client = AppMockAuthClient(googleHandler: { idToken, nonce in
            #expect(idToken == "google-id-token")
            #expect(nonce == "raw-google-nonce")
            return AuthSessionResult(tokens: tokens, profile: profile)
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedOut
        )

        await store.signInWithGoogle(
            GoogleSignInPayload(
                idToken: "google-id-token",
                rawNonce: "raw-google-nonce"
            )
        )

        #expect(try tokenStore.loadTokens() == tokens)
        #expect(store.state == .signedIn(profile))
        #expect(store.showAIConsentSheet == false)
    }

    @Test
    func acceptsAIConsentWithCurrentGDPRVersionAndUpdatesProfile() async {
        let unconsented = Self.makeProfile(consented: false)
        let consented = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(consentHandler: { _, version in
            #expect(version == GDPRConsentPolicy.currentVersion)
            return consented
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(unconsented),
            showAIConsentSheet: true
        )

        await store.acceptAIConsent()

        #expect(await client.recordedConsentVersions == [GDPRConsentPolicy.currentVersion])
        #expect(store.state == .signedIn(consented))
        #expect(store.showAIConsentSheet == false)
    }

    @Test
    func acceptAIConsentClearsSessionWhenUnauthenticated() async throws {
        let unconsented = Self.makeProfile(consented: false)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(
            refreshHandler: { _ throws(AuthError) in throw .unauthenticated },
            consentHandler: { _, _ throws(AuthError) in throw .unauthenticated }
        )
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let wiped = Mutex(false)
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(unconsented),
            showAIConsentSheet: true,
            onClearLocalData: {
                wiped.withLock { $0 = true }
            }
        )

        await store.acceptAIConsent()

        #expect(store.state == .signedOut)
        #expect(store.showAIConsentSheet == false)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(wiped.withLock { $0 } == true)
    }

    @Test
    func signsOutRevokesRefreshTokenAndClearsKeychain() async throws {
        let tokens = Self.makeTokens()
        let profile = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: tokens)
        let client = AppMockAuthClient()
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let wiped = Mutex(false)
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(profile),
            onClearLocalData: {
                wiped.withLock { $0 = true }
            }
        )

        await store.signOut()

        #expect(await client.logoutRefreshTokens == [tokens.refreshToken])
        #expect(try tokenStore.loadTokens() == nil)
        #expect(wiped.withLock { $0 } == true)
        #expect(store.state == .signedOut)
    }

    @Test
    func revokesAIConsentUpdatesProfileWithoutRepromptingSheet() async {
        let consented = Self.makeProfile(consented: true)
        let revoked = Self.makeProfile(consented: false)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(revokeConsentHandler: { accessToken in
            #expect(accessToken == "jwt-access-valid")
            return revoked
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(consented)
        )

        let updated = await store.revokeAIConsent()

        #expect(updated == revoked)
        #expect(await client.revokeConsentCallCount == 1)
        #expect(store.state == .signedIn(revoked))
        #expect(store.showAIConsentSheet == false)
        #expect(store.errorMessage == nil)
    }

    @Test
    func revokeAIConsentClearsSessionWhenUnauthenticated() async throws {
        let consented = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(
            refreshHandler: { _ throws(AuthError) in throw .unauthenticated },
            revokeConsentHandler: { _ throws(AuthError) in throw .unauthenticated }
        )
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let wiped = Mutex(false)
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(consented),
            onClearLocalData: {
                wiped.withLock { $0 = true }
            }
        )

        let updated = await store.revokeAIConsent()

        #expect(updated == nil)
        #expect(store.state == .signedOut)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(wiped.withLock { $0 } == true)
    }

    @Test
    func revokeAIConsentPreservesProfileAndReportsErrorOnServerFailure() async {
        let consented = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens())
        let client = AppMockAuthClient(revokeConsentHandler: { _ throws(AuthError) in
            throw .unavailable("Service unavailable")
        })
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { Self.fixedNow }
        )
        let store = AuthSessionStore(
            authClient: client,
            tokenCoordinator: coordinator,
            initialState: .signedIn(consented)
        )

        let updated = await store.revokeAIConsent()

        #expect(updated == nil)
        #expect(store.state == .signedIn(consented))
        #expect(
            store.errorMessage == "Could not update your AI preference right now. Check your connection and try again.")
    }
}
