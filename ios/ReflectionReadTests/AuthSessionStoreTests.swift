import Foundation
import ReflectionReadCore
import Synchronization
import Testing
@testable import ReflectionRead

@MainActor
struct AuthSessionStoreTests {
    nonisolated private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private static func makeTokens(userID: String? = nil) -> AuthTokens {
        AuthTokens(
            accessToken: "jwt-access-valid",
            refreshToken: "refresh-token-valid-123456",
            accessTokenExpiresAt: fixedNow.addingTimeInterval(900),
            userID: userID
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
        store.presentAIConsent()
        #expect(store.showAIConsentSheet == false)
        #expect(wiped.withLock { $0 } == true)
    }

    @Test
    func restoresUnconsentedAccountWithoutPrompting() async throws {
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
        var legacyOwnershipAllowed: Bool?
        store.prepareLocalStore = { id, allowLegacy throws(AuthError) in
            #expect(id == profile.id)
            legacyOwnershipAllowed = allowLegacy
        }

        await store.restoreSession()

        #expect(store.state == .signedIn(profile))
        #expect(store.showAIConsentSheet == false)
        #expect(legacyOwnershipAllowed == true)
        #expect(try tokenStore.loadTokens()?.userID == profile.id)
    }

    @Test
    func opensMatchingLocalLibraryBeforeValidationAndRetriesAfterTemporaryFailure() async {
        let profile = Self.makeProfile(consented: false)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: profile.id))
        let gate = TestAsyncGate()
        let calls = Mutex(0)
        let client = AppMockAuthClient(getMeHandler: { _ throws(AuthError) in
            let first = calls.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                await gate.signalStartedAndWaitToResume()
                throw .unavailable("Offline")
            }
            return profile
        })
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: client, now: { Self.fixedNow })
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)
        store.loadLocalProfile = { userID in
            #expect(userID == profile.id)
            return profile
        }

        async let restoration: Void = store.restoreSession()
        await gate.waitUntilStarted()
        #expect(store.state == .signedIn(profile))
        #expect(store.isLocalOnly)
        #expect(store.isValidating)
        store.presentAIConsent()
        #expect(store.showAIConsentSheet == false)
        await store.retryValidation()
        #expect(calls.withLock { $0 } == 1)
        await gate.resume()
        await restoration

        #expect(store.state == .signedIn(profile))
        #expect(store.isLocalOnly)
        #expect(store.isValidating == false)
        #expect(store.showAIConsentSheet == false)
        #expect(store.errorMessage == nil)
        await store.retryValidation()
        #expect(store.isLocalOnly == false)
        #expect(store.showAIConsentSheet == false)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test(arguments: [nil, "other-account"] as [String?])
    func doesNotDisplayAnUnlinkedOrMismatchedLocalProfile(userID: String?) async {
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: userID))
        let client = AppMockAuthClient(getMeHandler: { _ throws(AuthError) in throw .unavailable("Offline") })
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: client, now: { Self.fixedNow })
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)
        store.loadLocalProfile = { _ in Self.makeProfile(consented: true) }

        await store.restoreSession()

        #expect(store.state == .signedOut)
        #expect(store.isLocalOnly == false)
        #expect(store.errorMessage != nil)
    }

    @Test
    func reconnectDuringValidationRetriesOnceAfterTemporaryFailure() async {
        let profile = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: profile.id))
        let gate = TestAsyncGate()
        let calls = Mutex(0)
        let client = AppMockAuthClient(getMeHandler: { _ throws(AuthError) in
            let attempt = calls.withLock { count in
                count += 1
                return count
            }
            if attempt == 1 {
                await gate.signalStartedAndWaitToResume()
                throw .unavailable("Offline")
            }
            return profile
        })
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: client, now: { Self.fixedNow })
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)
        store.loadLocalProfile = { _ in profile }

        async let restore: Void = store.restoreSession()
        await gate.waitUntilStarted()
        await store.connectionRestored()
        await store.connectionRestored()
        await gate.resume()
        await restore
        #expect(store.isLocalOnly == false)
        #expect(store.isValidating == false)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test(arguments: [false, true])
    func lateValidationCannotReplaceOrClearANewAccount(rejected: Bool) async throws {
        let profile = Self.makeProfile(consented: false)
        let next = ReaderProfile(id: "other-account", aiConsentAt: Self.fixedNow)
        let nextTokens = Self.makeTokens(userID: next.id)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: profile.id))
        let gate = TestAsyncGate()
        let client = AppMockAuthClient(
            googleHandler: { _, _ in AuthSessionResult(tokens: nextTokens, profile: next) },
            getMeHandler: { _ throws(AuthError) in
                await gate.signalStartedAndWaitToResume()
                if rejected { throw .unauthenticated }
                return profile
            }
        )
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: client, now: { Self.fixedNow })
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)
        store.loadLocalProfile = { _ in profile }

        async let restoration: Void = store.restoreSession()
        await gate.waitUntilStarted()
        await store.signOut()
        await store.signInWithGoogle(GoogleSignInPayload(idToken: "google-id-token", rawNonce: "raw-google-nonce"))
        await gate.resume()
        await restoration

        #expect(store.state == .signedIn(next))
        #expect(store.isLocalOnly == false)
        #expect(store.showAIConsentSheet == false)
        #expect(try tokenStore.loadTokens() == nextTokens)
    }

    @Test
    func refusesVerifiedSignInWhenLocalOwnershipCannotBeEstablished() async throws {
        let profile = Self.makeProfile(consented: true)
        let tokens = Self.makeTokens()
        let tokenStore = AppTestTokenStore()
        let client = AppMockAuthClient(googleHandler: { _, _ in AuthSessionResult(tokens: tokens, profile: profile) })
        let coordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: client)
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator, initialState: .signedOut)
        store.prepareLocalStore = { id, allowLegacy throws(AuthError) in
            #expect(id == profile.id)
            #expect(allowLegacy == false)
            throw .unavailable("Cannot open the local store.")
        }

        await store.signInWithGoogle(GoogleSignInPayload(idToken: "google-id-token", rawNonce: "raw-google-nonce"))

        #expect(store.state == .signedOut)
        #expect(try tokenStore.loadTokens() == nil)
    }

    @Test
    func restoresFromRefreshResponseWithoutRequestingProfileAgain() async {
        let profile = Self.makeProfile(consented: true)
        let tokens = Self.makeTokens()
        let tokenStore = AppTestTokenStore(initialTokens: tokens)
        let client = AppMockAuthClient(
            refreshHandler: { _ in AuthSessionResult(tokens: tokens, profile: profile) },
            getMeHandler: { _ in
                Issue.record("Refresh already returned the current profile.")
                return profile
            }
        )
        let coordinator = SessionTokenCoordinator(
            tokenStore: tokenStore,
            authClient: client,
            now: { tokens.accessTokenExpiresAt }
        )
        let store = AuthSessionStore(authClient: client, tokenCoordinator: coordinator)

        await store.restoreSession()

        #expect(store.state == .signedIn(profile))
    }

    @Test
    func rejectedRestoreClearsSessionAndLibraryButPreservesAccountRecovery() async throws {
        let profile = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: profile.id))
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

        store.loadLocalProfile = { _ in profile }
        var endedUserIDs: [String?] = []
        store.onSessionEnded = { userID in
            endedUserIDs.append(userID)
        }
        await store.restoreSession()

        #expect(store.state == .signedOut)
        #expect(store.isLocalOnly == false)
        #expect(endedUserIDs == [nil])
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
    func appleSignInWaitsForAnExplicitCloudAIRequestAndAllowsDeferral() async throws {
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

        #expect(try tokenStore.loadTokens() == Self.makeTokens(userID: profile.id))
        #expect(seededName.withLock { $0 } == "Olga")
        #expect(store.state == .signedIn(profile))
        #expect(store.showAIConsentSheet == false)

        store.presentAIConsent()
        #expect(store.showAIConsentSheet)
        store.deferAIConsent()

        #expect(store.showAIConsentSheet == false)
        #expect(store.state == .signedIn(profile))
        store.presentAIConsent()
        #expect(store.showAIConsentSheet)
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

        #expect(try tokenStore.loadTokens() == Self.makeTokens(userID: profile.id))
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
    func unauthenticatedSessionExpiryPreservesLocalRecoveryKeys() async throws {
        let profile = Self.makeProfile(consented: true)
        let tokenStore = AppTestTokenStore(initialTokens: Self.makeTokens(userID: profile.id))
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
        var endedUserIDs: [String?] = []
        store.onSessionEnded = { userID in
            endedUserIDs.append(userID)
        }

        await store.handleUnauthenticatedSession()

        #expect(store.state == .signedOut)
        #expect(endedUserIDs == [nil])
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

        var endedUserIDs: [String?] = []
        store.onSessionEnded = { userID in
            endedUserIDs.append(userID)
        }
        let gate = TestAsyncGate()
        await client.pauseLogout(at: gate)
        async let signOut: Void = store.signOut()
        await gate.waitUntilStarted()
        let tokensDuringLogout = try? tokenStore.loadTokens()
        let wipedDuringLogout = wiped.withLock { $0 }
        await gate.resume()
        await signOut

        #expect(tokensDuringLogout == nil)
        #expect(wipedDuringLogout)
        #expect(endedUserIDs == [profile.id])
        #expect(await client.logoutRefreshTokens == [tokens.refreshToken])
        #expect(try tokenStore.loadTokens() == nil)
        #expect(wiped.withLock { $0 } == true)
        #expect(store.state == .signedOut)
    }

    @Test
    func revokesAIConsentUpdatesProfileWithoutRepromptingSheet() async {
        let consented = ReaderProfile(id: "reader", aiConsentAt: Self.fixedNow, updatedAt: Self.fixedNow)
        let revoked = ReaderProfile(id: consented.id, updatedAt: Self.fixedNow.addingTimeInterval(1))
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

        store.applyProfileUpdate(consented)
        #expect(store.state == .signedIn(revoked))

        let later = Self.fixedNow.addingTimeInterval(2)
        let grantedAgain = ReaderProfile(id: consented.id, aiConsentAt: later, updatedAt: later)
        store.applyProfileUpdate(grantedAgain)
        #expect(store.state == .signedIn(grantedAgain))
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
