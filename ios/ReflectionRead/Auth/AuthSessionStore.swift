import Foundation
import Network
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
    private(set) var isLocalOnly = false
    private(set) var isValidating = false
    private(set) var isAuthenticating = false
    private(set) var isSavingConsent = false
    private(set) var isSigningOut = false
    private(set) var isDeletingAccount = false
    var showAIConsentSheet = false
    var errorMessage: String?

    private var hasDeferredConsentThisSession = false
    private var sessionGeneration: UInt64 = 0
    private var reconnectedDuringValidation = false
    private var reconnectTask: Task<Void, Never>?
    private let authClient: any AuthClientProtocol
    private let tokenCoordinator: SessionTokenCoordinator
    private let onClearLocalData: (@Sendable () async -> Void)?
    var onSessionEnded: (@MainActor (String?) -> Void)?
    var onSeedInitialProfile: (@MainActor (String, String?) async -> Void)?
    var loadLocalProfile: (@MainActor (String) async -> ReaderProfile?)?
    var prepareLocalStore: (@MainActor (String) async throws(AuthError) -> Void)?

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

    isolated deinit {
        reconnectTask?.cancel()
    }

    func restoreSession() async {
        guard state == .restoring else { return }
        await validateSession()
    }

    func retryValidation() async {
        guard isLocalOnly else { return }
        await validateSession()
    }

    private func validateSession() async {
        guard !isValidating, !isSigningOut, !isDeletingAccount, !isAuthenticating else { return }
        let generation = sessionGeneration
        isValidating = true
        defer { isValidating = false }
        repeat {
            reconnectedDuringValidation = false
            await validateSessionOnce(generation: generation)
        } while reconnectedDuringValidation && isLocalOnly && generation == sessionGeneration
    }

    private func validateSessionOnce(generation: UInt64) async {
        do {
            if state == .restoring, let userID = try await tokenCoordinator.currentTokens()?.userID,
                !userID.isEmpty, let local = await loadLocalProfile?(userID), local.id == userID
            {
                guard generation == sessionGeneration else { return }
                isLocalOnly = true
                state = .signedIn(local)
                monitorReconnection()
            }

            guard generation == sessionGeneration else { return }
            let profile = try await tokenCoordinator.validatedProfile()
            guard generation == sessionGeneration else { return }
            try await prepareLocalStore?(profile.id)
            guard generation == sessionGeneration else { return }
            applySignedIn(profile)
        } catch AuthError.cancelled {
            return
        } catch AuthError.unauthenticated {
            guard generation == sessionGeneration else { return }
            await endSession()
        } catch {
            guard generation == sessionGeneration else { return }
            Self.logger.error("Session restore failed: \(error.localizedDescription, privacy: .private)")
            if isLocalOnly, case AuthError.unavailable = error { return }
            endLocalMode()
            state = .signedOut
            errorMessage = AppErrorMapper.message(for: error, context: .signIn)
        }
    }

    func connectionRestored() async {
        guard isLocalOnly else { return }
        if isValidating {
            reconnectedDuringValidation = true
        } else {
            await retryValidation()
        }
    }

    private func monitorReconnection() {
        reconnectTask = Task { [weak self] in
            var wasOffline = false
            for await path in NWPathMonitor() {
                guard !Task.isCancelled, let self else { return }
                if wasOffline && path.status == .satisfied {
                    await self.connectionRestored()
                }
                wasOffline = path.status != .satisfied
            }
        }
    }

    private func endLocalMode() {
        reconnectTask?.cancel()
        reconnectTask = nil
        isLocalOnly = false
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
        guard !isLocalOnly, !isSavingConsent else { return }
        let generation = sessionGeneration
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
            guard generation == sessionGeneration else { return }
            state = .signedIn(updatedProfile)
            showAIConsentSheet = false
        } catch AuthError.cancelled {
            return
        } catch AuthError.unauthenticated {
            guard generation == sessionGeneration else { return }
            await handleUnauthenticatedSession()
        } catch {
            guard generation == sessionGeneration else { return }
            Self.logger.error("Record AI consent failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .updateConsent)
        }
    }

    @discardableResult
    func revokeAIConsent() async -> ReaderProfile? {
        guard !isLocalOnly, !isSavingConsent else { return nil }
        let generation = sessionGeneration
        isSavingConsent = true
        errorMessage = nil
        defer { isSavingConsent = false }

        do {
            let client = authClient
            let updatedProfile = try await tokenCoordinator.performAuthenticated { accessToken throws(AuthError) in
                try await client.revokeAIConsent(accessToken: accessToken)
            }
            guard generation == sessionGeneration else { return nil }
            hasDeferredConsentThisSession = true
            showAIConsentSheet = false
            state = .signedIn(updatedProfile)
            return updatedProfile
        } catch AuthError.cancelled {
            return nil
        } catch AuthError.unauthenticated {
            guard generation == sessionGeneration else { return nil }
            await handleUnauthenticatedSession()
            return nil
        } catch {
            guard generation == sessionGeneration else { return nil }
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
        guard !isLocalOnly else { return }
        errorMessage = nil
        showAIConsentSheet = true
    }

    func signOut() async {
        guard !isSigningOut, !isDeletingAccount else { return }
        await endSession(logout: true)
    }

    private func endSession(logout: Bool = false, message: String? = nil) async {
        sessionGeneration &+= 1
        isSigningOut = true
        // A rejected launch check must not remove the account's only device recovery key.
        let userID: String? =
            if case let .signedIn(profile) = state, logout || !isLocalOnly {
                profile.id
            } else {
                nil
            }
        endLocalMode()
        state = .signedOut
        errorMessage = message
        showAIConsentSheet = false
        hasDeferredConsentThisSession = false
        let tokens = logout ? try? await tokenCoordinator.currentTokens() : nil
        try? await tokenCoordinator.clearSession()
        onSessionEnded?(userID)
        await onClearLocalData?()
        isSigningOut = false

        // Revoke only the previous session. Never put its credentials back into Keychain.
        guard let tokens else { return }
        do {
            try await authClient.logout(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken)
        } catch .unauthenticated {
            guard let renewed = try? await authClient.refreshSession(refreshToken: tokens.refreshToken) else { return }
            try? await authClient.logout(
                accessToken: renewed.tokens.accessToken, refreshToken: renewed.tokens.refreshToken)
        } catch {
            Self.logger.error("Could not sign out on the server: \(error.localizedDescription, privacy: .private)")
        }
    }

    func applyProfileUpdate(_ profile: ReaderProfile) {
        guard !isLocalOnly, case let .signedIn(current) = state, current.id == profile.id, current != profile else {
            return
        }
        state = .signedIn(profile)
    }

    func applyBillingSync(_ result: BillingSyncResult) {
        guard !isLocalOnly, case let .signedIn(current) = state else { return }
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
        guard !isLocalOnly, !isSigningOut, !isDeletingAccount else { return nil }
        isDeletingAccount = true
        errorMessage = nil
        defer { isDeletingAccount = false }

        do {
            try await remoteDelete()
        } catch .cancelled {
            return nil
        } catch .unauthenticated {
            await endSession(message: AuthError.unauthenticated.localizedDescription)
            return nil
        } catch {
            Self.logger.error("Account deletion failed: \(error.localizedDescription, privacy: .private)")
            return AppErrorMapper.message(for: error, context: .deleteAccount)
        }

        await endSession()
        return nil
    }

    func handleUnauthenticatedSession() async {
        guard !isDeletingAccount, !isSigningOut else { return }
        await endSession(message: AuthError.unauthenticated.localizedDescription)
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
        guard state == .signedOut, !isAuthenticating, !isSigningOut, !isDeletingAccount else { return }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        isAuthenticating = true
        errorMessage = nil
        defer { isAuthenticating = false }

        do {
            let result = try await action()
            guard generation == sessionGeneration else { return }
            try await prepareLocalStore?(result.profile.id)
            guard generation == sessionGeneration else { return }
            try await tokenCoordinator.storeSession(result.tokens)
            guard generation == sessionGeneration else { return }
            await onAuthenticated?(result.profile)
            guard generation == sessionGeneration else { return }
            hasDeferredConsentThisSession = false
            applySignedIn(result.profile)
        } catch AuthError.cancelled {
            return
        } catch {
            guard generation == sessionGeneration else { return }
            Self.logger.error("Sign-in failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = AppErrorMapper.message(for: error, context: .signIn)
        }
    }

    private func applySignedIn(_ profile: ReaderProfile) {
        endLocalMode()
        state = .signedIn(profile)
        if !profile.hasAIConsent && !hasDeferredConsentThisSession {
            showAIConsentSheet = true
        }
    }
}
