import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class VaultCoordinator {
    private let apiClient: (any VaultAPIClientProtocol)?
    private let keyStore: any VaultKeyStore
    private var generation: UInt64 = 0
    private var refreshTask: Task<Void, Never>?

    var state: VaultState
    var isWorking = false
    var errorMessage: String?
    var noticeMessage: String?
    var activeSheet: VaultSheet?
    var pendingRecoveryKeyDisplay: String?
    var onVaultCreated: (@MainActor (String) async -> Void)?
    var onVaultUnlocked: (@MainActor (String) async -> Void)?
    var onProRequired: (@MainActor (String) -> Void)?

    init(
        apiClient: (any VaultAPIClientProtocol)?,
        keyStore: any VaultKeyStore = KeychainVaultKeyStore(),
        initialState: VaultState = .unknown
    ) {
        self.apiClient = apiClient
        self.keyStore = keyStore
        self.state = initialState
    }

    func startRefresh(userID: String, allowAutoPresentUnlock: Bool = true) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshStatus(userID: userID, allowAutoPresentUnlock: allowAutoPresentUnlock)
        }
    }

    func refreshStatus(userID: String, allowAutoPresentUnlock: Bool = true) async {
        let startGeneration = generation
        errorMessage = nil
        noticeMessage = nil

        let storedKey: VaultStoredKey?
        do {
            storedKey = try keyStore.loadKey(for: userID)
        } catch {
            errorMessage = Self.describeVaultError(error)
            storedKey = nil
        }

        guard let apiClient else {
            if let storedKey {
                state = .unlocked(vault: nil, isSyncedToICloud: storedKey.isSyncedToICloud)
            } else if state == .unknown {
                state = .needsSetup
            }
            return
        }

        do {
            let remoteVault = try await apiClient.getVault()
            guard !Task.isCancelled, generation == startGeneration else { return }
            if let storedKey {
                state = .unlocked(vault: remoteVault, isSyncedToICloud: storedKey.isSyncedToICloud)
            } else {
                state = .needsUnlock(remoteVault)
                if allowAutoPresentUnlock && activeSheet == nil {
                    activeSheet = .unlock
                }
            }
        } catch .notFound {
            guard !Task.isCancelled, generation == startGeneration else { return }
            state = .needsSetup
        } catch {
            guard !Task.isCancelled, generation == startGeneration else { return }
            if let storedKey {
                state = .unlocked(vault: nil, isSyncedToICloud: storedKey.isSyncedToICloud)
            } else {
                state = .unavailable(AppErrorMapper.message(for: error, context: .vault))
            }
        }
    }

    @discardableResult
    func createVault(userID: String, syncToICloud: Bool) async -> Bool {
        guard let apiClient else {
            errorMessage = "Vault service is not available in preview mode."
            return false
        }
        guard !isWorking else { return false }

        let startGeneration = generation
        isWorking = true
        errorMessage = nil
        noticeMessage = nil
        defer { isWorking = false }

        let masterKey = VaultCrypto.generateMasterKey()
        let recoveryKey = RecoveryKey.generate()

        let wrapped: (recoverySalt: Data, wrappedMasterKey: Data)
        do {
            wrapped = try VaultCrypto.wrapMasterKey(masterKey, with: recoveryKey, userID: userID)
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }

        let remoteVault: UserVaultInfo
        do {
            remoteVault = try await apiClient.createVault(
                vaultVersion: VaultCrypto.currentVaultVersion,
                kdfID: VaultCrypto.kdfIDHKDFSHA256V1,
                recoverySalt: wrapped.recoverySalt,
                wrappedMasterKey: wrapped.wrappedMasterKey
            )
        } catch let .proRequired(message) {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            activeSheet = nil
            onProRequired?(AppErrorMapper.message(for: APIError.proRequired(message), context: .vault))
            return false
        } catch .alreadyExists {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            await refreshStatus(userID: userID, allowAutoPresentUnlock: false)
            guard !Task.isCancelled, generation == startGeneration else { return false }
            errorMessage = "A vault already exists on your account. Enter your Recovery Key to unlock it."
            if case .needsUnlock = state {
                activeSheet = .unlock
            }
            return false
        } catch {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return false
        }

        guard !Task.isCancelled, generation == startGeneration else { return false }

        // Always display the Recovery Key once the server persists the vault so the user cannot be locked out.
        pendingRecoveryKeyDisplay = recoveryKey.formatted

        do {
            try keyStore.saveKey(masterKey, for: userID, syncToICloud: syncToICloud)
            state = .unlocked(vault: remoteVault, isSyncedToICloud: syncToICloud)
            await onVaultCreated?(userID)
            return true
        } catch {
            if syncToICloud {
                do {
                    try keyStore.saveKey(masterKey, for: userID, syncToICloud: false)
                    state = .unlocked(vault: remoteVault, isSyncedToICloud: false)
                    noticeMessage = "Vault created. iCloud Keychain sync was unavailable, so the key was saved on this device only."
                    await onVaultCreated?(userID)
                    return true
                } catch {
                    state = .needsUnlock(remoteVault)
                    noticeMessage = "Vault created. Save this Recovery Key now, then use it to unlock this device."
                    return true
                }
            }
            state = .needsUnlock(remoteVault)
            noticeMessage = "Vault created. Save this Recovery Key now, then use it to unlock this device."
            return true
        }
    }

    @discardableResult
    func unlockVault(userID: String, recoveryKeyInput: String, syncToICloud: Bool) async -> Bool {
        guard !isWorking else { return false }

        let startGeneration = generation
        isWorking = true
        errorMessage = nil
        noticeMessage = nil
        defer { isWorking = false }

        let recoveryKey: RecoveryKey
        do {
            recoveryKey = try RecoveryKey(parsing: recoveryKeyInput)
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }

        let remoteVault: UserVaultInfo
        if let apiClient {
            do {
                remoteVault = try await apiClient.getVault()
            } catch {
                guard !Task.isCancelled, generation == startGeneration else { return false }
                if let cached = state.vaultInfo {
                    remoteVault = cached
                } else {
                    errorMessage = AppErrorMapper.message(for: error, context: .vault)
                    return false
                }
            }
            guard !Task.isCancelled, generation == startGeneration else { return false }
        } else if let cached = state.vaultInfo {
            remoteVault = cached
        } else {
            errorMessage = "Vault metadata is not available."
            return false
        }

        do {
            let masterKey = try VaultCrypto.unwrapMasterKey(
                remoteVault.wrappedMasterKey,
                with: recoveryKey,
                userID: userID,
                recoverySalt: remoteVault.recoverySalt,
                vaultVersion: remoteVault.vaultVersion
            )
            try keyStore.saveKey(masterKey, for: userID, syncToICloud: syncToICloud)
            state = .unlocked(vault: remoteVault, isSyncedToICloud: syncToICloud)
            await onVaultUnlocked?(userID)
            return true
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }
    }

    @discardableResult
    func rotateRecoveryKey(userID: String) async -> Bool {
        guard let apiClient else {
            errorMessage = "Vault service is not available in preview mode."
            return false
        }
        guard !isWorking else { return false }

        let startGeneration = generation
        isWorking = true
        errorMessage = nil
        noticeMessage = nil
        defer { isWorking = false }

        let storedKey: VaultStoredKey
        do {
            guard let loaded = try keyStore.loadKey(for: userID) else {
                errorMessage = Self.describeVaultError(.vaultLocked)
                return false
            }
            storedKey = loaded
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }

        let currentVault: UserVaultInfo
        if let existing = state.vaultInfo {
            currentVault = existing
        } else {
            do {
                currentVault = try await apiClient.getVault()
            } catch {
                guard !Task.isCancelled, generation == startGeneration else { return false }
                errorMessage = AppErrorMapper.message(for: error, context: .vault)
                return false
            }
            guard !Task.isCancelled, generation == startGeneration else { return false }
        }

        let newRecoveryKey = RecoveryKey.generate()
        let rewrapped: (recoverySalt: Data, wrappedMasterKey: Data)
        do {
            rewrapped = try VaultCrypto.wrapMasterKey(
                storedKey.masterKeyData,
                with: newRecoveryKey,
                userID: userID
            )
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }

        do {
            let updatedVault = try await apiClient.rotateRecoveryKey(
                expectedRecoveryKeyVersion: currentVault.recoveryKeyVersion,
                kdfID: VaultCrypto.kdfIDHKDFSHA256V1,
                recoverySalt: rewrapped.recoverySalt,
                wrappedMasterKey: rewrapped.wrappedMasterKey
            )
            guard !Task.isCancelled, generation == startGeneration else { return false }
            state = .unlocked(vault: updatedVault, isSyncedToICloud: storedKey.isSyncedToICloud)
            pendingRecoveryKeyDisplay = newRecoveryKey.formatted
            return true
        } catch let .proRequired(message) {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            activeSheet = nil
            onProRequired?(AppErrorMapper.message(for: APIError.proRequired(message), context: .vault))
            return false
        } catch .failedPrecondition {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            await refreshStatus(userID: userID, allowAutoPresentUnlock: false)
            guard !Task.isCancelled, generation == startGeneration else { return false }
            errorMessage = "Another device rotated your Recovery Key. Try rotating again."
            return false
        } catch {
            guard !Task.isCancelled, generation == startGeneration else { return false }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return false
        }
    }

    @discardableResult
    func setICloudKeychainSync(userID: String, enabled: Bool) -> Bool {
        errorMessage = nil
        do {
            guard let stored = try keyStore.loadKey(for: userID) else {
                errorMessage = Self.describeVaultError(.vaultLocked)
                return false
            }
            try keyStore.saveKey(stored.masterKeyData, for: userID, syncToICloud: enabled)
            state = .unlocked(vault: state.vaultInfo, isSyncedToICloud: enabled)
            return true
        } catch {
            errorMessage = Self.describeVaultError(error)
            return false
        }
    }

    func presentSheet(_ sheet: VaultSheet) {
        clearPendingRecoveryKey()
        activeSheet = sheet
    }

    func presentUnlockIfNeeded() {
        if case .needsUnlock = state, activeSheet == nil {
            activeSheet = .unlock
        }
    }

    func clearPendingRecoveryKey() {
        pendingRecoveryKeyDisplay = nil
        errorMessage = nil
        noticeMessage = nil
    }

    func clearError() {
        errorMessage = nil
    }

    func clearNotice() {
        noticeMessage = nil
    }

    func handleSignOut(userID: String?) {
        resetInMemoryState()
        if let userID {
            try? keyStore.deleteKey(for: userID, includeICloud: false)
        }
    }

    func handleAccountDeleted(userID: String) {
        resetInMemoryState()
        try? keyStore.deleteKey(for: userID, includeICloud: true)
    }

    private func resetInMemoryState() {
        generation &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        state = .unknown
        isWorking = false
        errorMessage = nil
        noticeMessage = nil
        activeSheet = nil
        pendingRecoveryKeyDisplay = nil
    }

    nonisolated static func describeVaultError(_ error: VaultError) -> String {
        switch error {
        case .invalidRecoveryKeyFormat:
            "Enter all 56 characters of your Recovery Key (14 groups of 4)."
        case .invalidRecoveryKeyChecksum:
            "That Recovery Key has a typo. Check each character and try again."
        case .authenticationFailed:
            "That Recovery Key does not match this vault."
        case .vaultLocked:
            "Unlock your encryption vault on this device first."
        case .vaultAlreadyExists:
            "A vault already exists for this account."
        case .versionConflict:
            "Another device updated your Recovery Key. Refresh and try again."
        case .keychainFailure:
            "Could not access Apple Keychain on this device. Try again."
        case .invalidKeyLength, .invalidEnvelope, .invalidChunkSize, .truncatedStream, .trailingStreamData, .ioFailure:
            "The encrypted vault data could not be verified."
        }
    }
}
