import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class VaultCoordinator {
    private let apiClient: (any VaultAPIClientProtocol)?
    private let keyStore: any VaultSetupKeyStore
    private var generation: UInt64 = 0
    private var pendingProRequiredReason: String?
    private(set) var hasPendingSetup = false
    private(set) var hasSavedRecoveryCode = false

    var state: VaultState
    var isWorking = false
    var errorMessage: String?
    var noticeMessage: String?
    var activeSheet: VaultSheet?
    var pendingRecoveryKeyDisplay: String?
    var onVaultCreated: (@MainActor (String) async -> Void)?
    var onVaultUnlocked: (@MainActor (String) -> Void)?
    var onProRequired: (@MainActor (String) -> Void)?

    init(
        apiClient: (any VaultAPIClientProtocol)?,
        keyStore: any VaultSetupKeyStore = KeychainVaultKeyStore(),
        initialState: VaultState = .unknown
    ) {
        self.apiClient = apiClient
        self.keyStore = keyStore
        self.state = initialState
    }

    func retryUnavailableVault(userID: String) async {
        guard case .unavailable = state, !isWorking else { return }
        let startGeneration = generation
        state = .unknown
        await refreshStatus(userID: userID)
        guard isActive(generation: startGeneration), state.isUnlocked else { return }
        onVaultUnlocked?(userID)
    }

    func refreshStatus(userID: String) async {
        guard !isWorking else { return }
        let startGeneration = generation
        errorMessage = nil
        noticeMessage = nil
        let vault: UserVaultInfo?
        do {
            vault = try await apiClient?.getVault()
        } catch .notFound {
            vault = nil
        } catch {
            let stored = await Task.detached { [keyStore] in
                try? keyStore.loadKey(for: userID)
            }.value
            guard isActive(generation: startGeneration) else { return }
            if let stored {
                state = .unlocked(vault: nil, isSyncedToICloud: stored.isSyncedToICloud)
            } else {
                state = .unavailable(AppErrorMapper.message(for: error, context: .vault))
            }
            return
        }

        guard isActive(generation: startGeneration) else { return }
        do {
            let local = try await Self.readKeys(from: keyStore, userID: userID)
            guard isActive(generation: startGeneration) else { return }
            if let vault {
                try applyStatus(vault: vault, local: local, userID: userID)
            } else {
                hasPendingSetup = local.recovery?.isPending == true
                hasSavedRecoveryCode = false
                state = .needsSetup
            }
        } catch {
            guard isActive(generation: startGeneration) else { return }
            state = .unavailable(Self.describeVaultError(error))
        }
    }

    private typealias LocalKeys = (stored: VaultStoredKey?, recovery: VaultRecoveryRecord?)

    @concurrent
    private static func readKeys(from store: any VaultSetupKeyStore, userID: String) async throws(VaultError)
        -> LocalKeys
    {
        try (store.loadKey(for: userID), store.loadRecovery(for: userID))
    }

    @discardableResult
    private func applyStatus(
        vault: UserVaultInfo, local: LocalKeys, userID: String
    ) throws(VaultError) -> VaultRecoveryRecord? {
        let stored = local.stored
        var recovery = local.recovery
        if let saved = recovery, !saved.matches(vault) {
            try keyStore.deleteRecovery(for: userID)
            recovery = nil
        }
        hasPendingSetup = recovery?.isPending == true && stored == nil
        hasSavedRecoveryCode = recovery?.isPending == false
        if let stored {
            state = .unlocked(vault: vault, isSyncedToICloud: stored.isSyncedToICloud)
        } else {
            state = hasPendingSetup ? .needsSetup : .needsUnlock(vault)
        }
        return recovery
    }

    @discardableResult
    func retryKeychainUnlock(userID: String) async -> Bool {
        guard case let .needsUnlock(vault) = state, !isWorking else { return false }
        let startGeneration = generation
        do {
            let local = try await Self.readKeys(from: keyStore, userID: userID)
            guard isActive(generation: startGeneration), state == .needsUnlock(vault), local.stored != nil else {
                return false
            }
            try applyStatus(vault: vault, local: local, userID: userID)
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = Self.describeVaultError(error)
            return false
        }
        errorMessage = nil
        noticeMessage = nil
        onVaultUnlocked?(userID)
        return true
    }

    @discardableResult
    func enableAutomaticSync(userID: String) async -> Bool {
        await createVault(userID: userID, syncToICloud: true)
    }

    @discardableResult
    func createVault(userID: String, syncToICloud: Bool) async -> Bool {
        guard let apiClient, !isWorking else { return false }
        let startGeneration = beginOperation()
        defer { if generation == startGeneration { isWorking = false } }

        let vault: UserVaultInfo
        do {
            vault = try await apiClient.getVault()
        } catch .notFound {
            guard isActive(generation: startGeneration) else { return false }
            let staged: VaultRecoveryRecord
            do {
                staged = try stageSetup(userID: userID)
            } catch {
                errorMessage = Self.describeVaultError(error)
                return false
            }
            do {
                vault = try await apiClient.createVault(
                    vaultVersion: VaultCrypto.currentVaultVersion,
                    kdfID: VaultCrypto.kdfIDHKDFSHA256V1,
                    recoverySalt: staged.recoverySalt,
                    wrappedMasterKey: staged.wrappedMasterKey
                )
            } catch let .proRequired(message) {
                guard isActive(generation: startGeneration) else { return false }
                requestProUpgrade(message: message)
                return false
            } catch {
                // A competing device or a lost response can leave the vault registered.
                guard isActive(generation: startGeneration) else { return false }
                do {
                    vault = try await apiClient.getVault()
                } catch {
                    guard isActive(generation: startGeneration) else { return false }
                    errorMessage = AppErrorMapper.message(for: error, context: .vault)
                    return false
                }
            }
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return false
        }

        guard isActive(generation: startGeneration) else { return false }
        do {
            let local = try await Self.readKeys(from: keyStore, userID: userID)
            guard isActive(generation: startGeneration) else { return false }
            let recovery = try applyStatus(vault: vault, local: local, userID: userID)
            if local.stored != nil {
                onVaultUnlocked?(userID)
                return true
            }
            guard let recovery, recovery.isPending else { return false }
            if !syncToICloud {
                pendingRecoveryKeyDisplay = try recovery.code().formatted
                return true
            }
            return await activate(recovery, vault: vault, userID: userID, syncToICloud: true)
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = Self.describeVaultError(error)
            return false
        }
    }

    private func stageSetup(userID: String) throws(VaultError) -> VaultRecoveryRecord {
        guard try keyStore.loadKey(for: userID) == nil else { throw .invalidEnvelope }
        if let staged = try keyStore.loadRecovery(for: userID) {
            guard staged.isPending else { throw .invalidEnvelope }
            hasPendingSetup = true
            return staged
        }
        let staged = try VaultRecoveryRecord(
            masterKey: VaultCrypto.generateMasterKey(),
            userID: userID,
            version: 1,
            isPending: true
        )
        try keyStore.saveRecovery(staged, for: userID)
        guard try keyStore.loadRecovery(for: userID) == staged else { throw .invalidEnvelope }
        hasPendingSetup = true
        return staged
    }

    func confirmManualSetup(userID: String) async -> Bool {
        guard let apiClient, !isWorking, let pendingRecoveryKeyDisplay else { return false }
        let startGeneration = beginOperation()
        defer { if generation == startGeneration { isWorking = false } }
        let vault: UserVaultInfo
        do {
            vault = try await apiClient.getVault()
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return false
        }
        guard isActive(generation: startGeneration) else { return false }
        do {
            let local = try await Self.readKeys(from: keyStore, userID: userID)
            guard isActive(generation: startGeneration) else { return false }
            guard let staged = try applyStatus(vault: vault, local: local, userID: userID),
                staged.isPending, try staged.code().formatted == pendingRecoveryKeyDisplay
            else {
                self.pendingRecoveryKeyDisplay = nil
                errorMessage = "The recovery code changed. Check your other device."
                return false
            }
            return await activate(staged, vault: vault, userID: userID, syncToICloud: false)
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = Self.describeVaultError(error)
            return false
        }
    }

    private func activate(
        _ staged: VaultRecoveryRecord,
        vault: UserVaultInfo,
        userID: String,
        syncToICloud: Bool
    ) async -> Bool {
        do {
            let masterKey = try staged.masterKey(for: userID)
            try keyStore.saveKey(masterKey, for: userID, syncToICloud: syncToICloud)
        } catch {
            errorMessage =
                syncToICloud
                ? "Could not save to iCloud Keychain. Try again or use a recovery code."
                : Self.describeVaultError(error)
            return false
        }
        var saved = staged
        saved.isPending = false
        hasSavedRecoveryCode = (try? keyStore.saveRecovery(saved, for: userID)) != nil
        hasPendingSetup = false
        state = .unlocked(vault: vault, isSyncedToICloud: syncToICloud)
        await onVaultCreated?(userID)
        return true
    }

    func recoveryCode(userID: String) async -> String? {
        guard let apiClient, !isWorking, hasSavedRecoveryCode else { return nil }
        let startGeneration = beginOperation()
        defer { if generation == startGeneration { isWorking = false } }
        let vault: UserVaultInfo
        do {
            vault = try await apiClient.getVault()
        } catch {
            guard isActive(generation: startGeneration) else { return nil }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return nil
        }
        guard isActive(generation: startGeneration) else { return nil }
        do {
            let local = try await Self.readKeys(from: keyStore, userID: userID)
            guard isActive(generation: startGeneration) else { return nil }
            guard let saved = try applyStatus(vault: vault, local: local, userID: userID), !saved.isPending else {
                errorMessage = "This recovery code is no longer available on this device."
                return nil
            }
            let masterKey = try saved.masterKey(for: userID)
            if let stored = local.stored, stored.masterKeyData != masterKey {
                errorMessage = Self.describeVaultError(.authenticationFailed)
                return nil
            }
            return try saved.code().formatted
        } catch {
            guard isActive(generation: startGeneration) else { return nil }
            errorMessage = Self.describeVaultError(error)
            return nil
        }
    }

    private func beginOperation() -> UInt64 {
        generation &+= 1
        isWorking = true
        errorMessage = nil
        noticeMessage = nil
        return generation
    }

    @discardableResult
    func unlockVault(userID: String, recoveryKeyInput: String, syncToICloud: Bool) async -> Bool {
        guard !isWorking else { return false }

        let startGeneration = beginOperation()
        defer { if generation == startGeneration { isWorking = false } }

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
                guard isActive(generation: startGeneration) else { return false }
                if let cached = state.vaultInfo {
                    remoteVault = cached
                } else {
                    errorMessage = AppErrorMapper.message(for: error, context: .vault)
                    return false
                }
            }
            guard isActive(generation: startGeneration) else { return false }
        } else if let cached = state.vaultInfo {
            remoteVault = cached
        } else {
            errorMessage = "The app could not find your synced library."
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
            hasPendingSetup = false
            state = .unlocked(vault: remoteVault, isSyncedToICloud: syncToICloud)
            onVaultUnlocked?(userID)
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

        let startGeneration = beginOperation()
        defer { if generation == startGeneration { isWorking = false } }

        let storedKey: VaultStoredKey
        do {
            guard let loaded = try keyStore.loadKey(for: userID) else {
                errorMessage = Self.lockedVaultMessage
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
                guard isActive(generation: startGeneration) else { return false }
                errorMessage = AppErrorMapper.message(for: error, context: .vault)
                return false
            }
            guard isActive(generation: startGeneration) else { return false }
        }

        let rewrapped: VaultRecoveryRecord
        do {
            rewrapped = try VaultRecoveryRecord(
                masterKey: storedKey.masterKeyData,
                userID: userID,
                version: currentVault.recoveryKeyVersion + 1,
                isPending: false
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
            guard isActive(generation: startGeneration) else { return false }
            state = .unlocked(vault: updatedVault, isSyncedToICloud: storedKey.isSyncedToICloud)
            guard rewrapped.matches(updatedVault) else {
                errorMessage = Self.describeVaultError(.invalidEnvelope)
                return false
            }
            hasSavedRecoveryCode = (try? keyStore.saveRecovery(rewrapped, for: userID)) != nil
            pendingRecoveryKeyDisplay = try? rewrapped.code().formatted
            return true
        } catch let .proRequired(message) {
            guard isActive(generation: startGeneration) else { return false }
            requestProUpgrade(message: message)
            return false
        } catch .failedPrecondition {
            guard isActive(generation: startGeneration) else { return false }
            isWorking = false
            await refreshStatus(userID: userID)
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = "Another device changed your recovery code. Try again."
            return false
        } catch {
            guard isActive(generation: startGeneration) else { return false }
            errorMessage = AppErrorMapper.message(for: error, context: .vault)
            return false
        }
    }

    func presentSheet(_ sheet: VaultSheet) {
        clearPendingRecoveryKey()
        activeSheet = sheet
    }

    func handleSheetDismissed() {
        clearPendingRecoveryKey()
        if let reason = pendingProRequiredReason {
            pendingProRequiredReason = nil
            onProRequired?(reason)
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
            if (try? keyStore.loadRecovery(for: userID))?.isPending != true {
                try? keyStore.deleteRecovery(for: userID)
            }
            try? keyStore.deleteKey(for: userID, includeICloud: false)
        }
    }

    func handleAccountDeleted(userID: String) {
        resetInMemoryState()
        try? keyStore.deleteRecovery(for: userID)
        try? keyStore.deleteKey(for: userID, includeICloud: true)
    }

    private func resetInMemoryState() {
        generation &+= 1
        pendingProRequiredReason = nil
        hasPendingSetup = false
        hasSavedRecoveryCode = false
        state = .unknown
        isWorking = false
        errorMessage = nil
        noticeMessage = nil
        activeSheet = nil
        pendingRecoveryKeyDisplay = nil
    }

    private func isActive(generation startGeneration: UInt64) -> Bool {
        !Task.isCancelled && generation == startGeneration
    }

    private func requestProUpgrade(message: String) {
        let reason = AppErrorMapper.message(for: APIError.proRequired(message), context: .vault)
        if activeSheet != nil {
            pendingProRequiredReason = reason
            activeSheet = nil
        } else {
            onProRequired?(reason)
        }
    }

    private static let lockedVaultMessage = "Restore your library on this iPhone first."

    nonisolated static func describeVaultError(_ error: VaultError) -> String {
        switch error {
        case .invalidRecoveryKeyFormat:
            "Enter all 56 characters of your recovery code (14 groups of 4)."
        case .invalidRecoveryKeyChecksum:
            "There is a typo in the recovery code. Check each character and try again."
        case .authenticationFailed:
            "This recovery code does not match your library."
        case .keychainFailure:
            "Could not access Apple Keychain on this device. Try again."
        case .invalidKeyLength, .invalidEnvelope, .invalidChunkSize, .truncatedStream, .trailingStreamData, .ioFailure:
            "The app could not verify your encrypted library."
        }
    }
}
