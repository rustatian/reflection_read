import Foundation
import Observation
import OSLog
import ReflectionReadCore

@MainActor
@Observable
final class AuthSessionStore {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "AuthSessionStore"
    )

    private(set) var state: AuthState
    private(set) var isAuthenticating = false
    private(set) var isSavingConsent = false
    private(set) var isSigningOut = false
    private(set) var isDeletingAccount = false
    var showAIConsentSheet = false
    var errorMessage: String?

    private var hasDeferredConsentThisSession = false
    private let authClient: any AuthClientProtocol
    private let tokenCoordinator: SessionTokenCoordinator
    private let onClearLocalData: (@Sendable () async -> Void)?
    var onSeedInitialProfile: (@MainActor (String, String?) async -> Void)?

    init(
        authClient: any AuthClientProtocol,
        tokenCoordinator: SessionTokenCoordinator,
        initialState: AuthState = .restoring,
        showAIConsentSheet: Bool = false,
        onClearLocalData: (@Sendable () async -> Void)? = nil
    ) {
        self.authClient = authClient
        self.tokenCoordinator = tokenCoordinator
        self.state = initialState
        self.showAIConsentSheet = showAIConsentSheet
        self.onClearLocalData = onClearLocalData
    }

    func restoreSession() async {
        guard state == .restoring else { return }

        do {
            guard try await tokenCoordinator.currentTokens() != nil else {
                await onClearLocalData?()
                state = .signedOut
                return
            }

            let client = authClient
            let profile = try await tokenCoordinator.performAuthenticated { accessToken throws(AuthError) in
                try await client.getMe(accessToken: accessToken)
            }
            applySignedIn(profile)
        } catch AuthError.cancelled {
            return
        } catch AuthError.unauthenticated {
            try? await tokenCoordinator.clearSession()
            await onClearLocalData?()
            state = .signedOut
        } catch {
            Self.logger.error("Session restore failed: \(error.localizedDescription, privacy: .private)")
            state = .signedOut
            errorMessage = AppErrorMapper.message(for: error, context: .signIn)
        }
    }

    func signInWithApple(_ payload: AppleSignInPayload) async {
        let localDisplayName = payload.displayName
        await performSignIn(
            onAuthenticated: { profile in
                await self.onSeedInitialProfile?(profile.id, localDisplayName)
            },
            { () async throws(AuthError) in
                try await self.authClient.signInWithApple(
                    idToken: payload.idToken,
                    authorizationCode: payload.authorizationCode,
                    rawNonce: payload.rawNonce
                )
            }
        )
    }

    func signInWithGoogle(_ payload: GoogleSignInPayload) async {
        await performSignIn { () async throws(AuthError) in
            try await self.authClient.signInWithGoogle(
                idToken: payload.idToken,
                rawNonce: payload.rawNonce
            )
        }
    }

    func acceptAIConsent() async {
        guard !isSavingConsent else { return }
        isSavingConsent = true
        errorMessage = nil
        defer { isSavingConsent = false }

        do {
            let client = authClient
            let updatedProfile = try await tokenCoordinator.performAuthenticated { accessToken throws(AuthError) in
                try await client.recordAIConsent(
                    accessToken: accessToken,
                    consentVersion: GDPRConsentPolicy.currentVersion
                )
            }
            state = .signedIn(updatedProfile)
            showAIConsentSheet = false
        } catch AuthError.cancelled {
            return
        } catch AuthError.unauthenticated {
            await handleUnauthenticatedSession()
        } catch {
            Self.logger.error("Record AI consent failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .updateConsent)
        }
    }

    @discardableResult
    func revokeAIConsent() async -> ReaderProfile? {
        guard !isSavingConsent else { return nil }
        isSavingConsent = true
        errorMessage = nil
        defer { isSavingConsent = false }

        do {
            let client = authClient
            let updatedProfile = try await tokenCoordinator.performAuthenticated { accessToken throws(AuthError) in
                try await client.revokeAIConsent(accessToken: accessToken)
            }
            hasDeferredConsentThisSession = true
            showAIConsentSheet = false
            state = .signedIn(updatedProfile)
            return updatedProfile
        } catch AuthError.cancelled {
            return nil
        } catch AuthError.unauthenticated {
            await handleUnauthenticatedSession()
            return nil
        } catch {
            Self.logger.error("Revoke AI consent failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .updateConsent)
            return nil
        }
    }

    func deferAIConsent() {
        hasDeferredConsentThisSession = true
        showAIConsentSheet = false
        errorMessage = nil
    }

    func handleConsentSheetDismissed() {
        errorMessage = nil
        if case let .signedIn(profile) = state, !profile.hasAIConsent {
            hasDeferredConsentThisSession = true
        }
    }

    func presentAIConsent() {
        errorMessage = nil
        showAIConsentSheet = true
    }

    func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        errorMessage = nil
        showAIConsentSheet = false
        hasDeferredConsentThisSession = false
        defer { isSigningOut = false }

        if let tokens = try? await tokenCoordinator.currentTokens() {
            let client = authClient
            _ = try? await tokenCoordinator.performAuthenticated { accessToken throws(AuthError) in
                try await client.logout(accessToken: accessToken, refreshToken: tokens.refreshToken)
            }
        }

        try? await tokenCoordinator.clearSession()
        if let onClearLocalData {
            await onClearLocalData()
        }
        state = .signedOut
    }

    func applyProfileUpdate(_ profile: ReaderProfile) {
        guard case let .signedIn(current) = state, current.id == profile.id, current != profile else { return }
        state = .signedIn(profile)
    }

    func applyBillingSync(_ result: BillingSyncResult) {
        guard case let .signedIn(current) = state else { return }
        state = .signedIn(
            ReaderProfile(
                id: current.id,
                aiConsentAt: current.aiConsentAt,
                entitlement: result.entitlement,
                quota: result.quota,
                updatedAt: current.updatedAt
            )
        )
    }

    func deleteAccount(
        remoteDelete: @MainActor () async throws(APIError) -> Void
    ) async -> String? {
        guard !isDeletingAccount else { return nil }
        isDeletingAccount = true
        errorMessage = nil
        defer { isDeletingAccount = false }

        do {
            try await remoteDelete()
        } catch .cancelled {
            return nil
        } catch .unauthenticated {
            await resetUnauthenticatedSession()
            return nil
        } catch {
            Self.logger.error("Account deletion failed: \(error.localizedDescription, privacy: .private)")
            return AppErrorMapper.message(for: error, context: .deleteAccount)
        }

        showAIConsentSheet = false
        hasDeferredConsentThisSession = false
        try? await tokenCoordinator.clearSession()
        await onClearLocalData?()
        state = .signedOut
        return nil
    }

    func handleUnauthenticatedSession() async {
        guard !isDeletingAccount, !isSigningOut else { return }
        await resetUnauthenticatedSession()
    }

    private func resetUnauthenticatedSession() async {
        try? await tokenCoordinator.clearSession()
        await onClearLocalData?()
        showAIConsentSheet = false
        hasDeferredConsentThisSession = false
        state = .signedOut
        errorMessage = AuthError.unauthenticated.localizedDescription
    }

    func reportError(_ error: AuthError) {
        guard error != .cancelled else { return }
        errorMessage = AppErrorMapper.message(for: error, context: .signIn)
    }

    func clearError() {
        errorMessage = nil
    }

    private func performSignIn(
        onAuthenticated: (@MainActor (ReaderProfile) async -> Void)? = nil,
        _ action: () async throws(AuthError) -> AuthSessionResult
    ) async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        errorMessage = nil
        defer { isAuthenticating = false }

        do {
            let result = try await action()
            try await tokenCoordinator.storeSession(result.tokens)
            await onAuthenticated?(result.profile)
            hasDeferredConsentThisSession = false
            applySignedIn(result.profile)
        } catch AuthError.cancelled {
            return
        } catch {
            Self.logger.error("Sign-in failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .signIn)
        }
    }

    private func applySignedIn(_ profile: ReaderProfile) {
        state = .signedIn(profile)
        if !profile.hasAIConsent && !hasDeferredConsentThisSession {
            showAIConsentSheet = true
        }
    }
}
