import Foundation
import ReflectionReadCore
import Synchronization
import Testing
@testable import ReflectionRead

private final class InMemoryVaultKeyStore: VaultKeyStore, Sendable {
    private struct Storage {
        var keys: [String: VaultStoredKey] = [:]
        var failICloudSave = false
        var failLocalSave = false
    }

    private let storage = Mutex(Storage())

    func setSaveFailures(iCloud: Bool = false, local: Bool = false) {
        storage.withLock {
            $0.failICloudSave = iCloud
            $0.failLocalSave = local
        }
    }

    func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey? {
        storage.withLock { $0.keys[userID.lowercased()] }
    }

    func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError) {
        try storage.withLock { state throws(VaultError) in
            if syncToICloud && state.failICloudSave {
                throw .keychainFailure(-34018)
            }
            if !syncToICloud && state.failLocalSave {
                throw .keychainFailure(-25308)
            }
            state.keys[userID.lowercased()] = VaultStoredKey(
                masterKeyData: masterKeyData,
                isSyncedToICloud: syncToICloud
            )
        }
    }

    func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError) {
        storage.withLock { state in
            let key = userID.lowercased()
            guard let existing = state.keys[key] else { return }
            if includeICloud || !existing.isSyncedToICloud {
                state.keys.removeValue(forKey: key)
            }
        }
    }
}

private actor MockVaultAPIClient: VaultAPIClientProtocol {
    var storedVault: UserVaultInfo?
    var getError: APIError?
    var createError: APIError?
    var rotateError: APIError?
    var getContinuation: CheckedContinuation<Void, Never>?
    var pauseNextGet = false

    func setStoredVault(_ vault: UserVaultInfo?) {
        storedVault = vault
    }

    func setGetError(_ error: APIError?) {
        getError = error
    }

    func setCreateError(_ error: APIError?) {
        createError = error
    }

    func setRotateError(_ error: APIError?) {
        rotateError = error
    }

    func setPauseNextGet(_ pause: Bool) {
        pauseNextGet = pause
    }

    func resumePausedGet() {
        getContinuation?.resume()
        getContinuation = nil
    }

    func getVault() async throws(APIError) -> UserVaultInfo {
        if pauseNextGet {
            pauseNextGet = false
            await withCheckedContinuation { continuation in
                getContinuation = continuation
            }
        }
        if let getError {
            throw getError
        }
        guard let storedVault else {
            throw .notFound("vault not found")
        }
        return storedVault
    }

    func createVault(
        vaultVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo {
        if let createError {
            throw createError
        }
        if storedVault != nil {
            throw .alreadyExists("vault already exists")
        }
        let now = Date()
        let created = UserVaultInfo(
            vaultVersion: vaultVersion,
            kdfID: kdfID,
            recoverySalt: recoverySalt,
            wrappedMasterKey: wrappedMasterKey,
            recoveryKeyVersion: 1,
            createdAt: now,
            updatedAt: now
        )
        storedVault = created
        return created
    }

    func rotateRecoveryKey(
        expectedRecoveryKeyVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo {
        if let rotateError {
            throw rotateError
        }
        guard let current = storedVault else {
            throw .notFound("vault not found")
        }
        guard current.recoveryKeyVersion == expectedRecoveryKeyVersion else {
            throw .failedPrecondition("recovery key version conflict")
        }
        let updated = UserVaultInfo(
            vaultVersion: current.vaultVersion,
            kdfID: kdfID,
            recoverySalt: recoverySalt,
            wrappedMasterKey: wrappedMasterKey,
            recoveryKeyVersion: current.recoveryKeyVersion + 1,
            createdAt: current.createdAt,
            updatedAt: Date()
        )
        storedVault = updated
        return updated
    }
}

@Suite("VaultCoordinator Lifecycle and Recovery Key Flows")
@MainActor
struct VaultCoordinatorTests {
    @Test("Create, restore on fresh device, rotate key, toggle iCloud sync, and delete account")
    func fullVaultLifecycle() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let deviceAKeys = InMemoryVaultKeyStore()

        // 1. Fresh account sees needsSetup.
        let coordinatorA = VaultCoordinator(apiClient: api, keyStore: deviceAKeys)
        await coordinatorA.refreshStatus(userID: userID)
        #expect(coordinatorA.state == .needsSetup)

        // 2. Create vault stores key locally and exposes Recovery Key once.
        let created = await coordinatorA.createVault(userID: userID, syncToICloud: false)
        #expect(created)
        #expect(coordinatorA.state.isUnlocked)
        #expect(coordinatorA.state.isSyncedToICloud == false)
        let originalRK = try #require(coordinatorA.pendingRecoveryKeyDisplay)
        let originalMasterKey = try #require(try deviceAKeys.loadKey(for: userID)?.masterKeyData)

        coordinatorA.clearPendingRecoveryKey()
        #expect(coordinatorA.pendingRecoveryKeyDisplay == nil)

        // 3. Second device without local key sees needsUnlock and RootView presents unlock once.
        let deviceBKeys = InMemoryVaultKeyStore()
        let coordinatorB = VaultCoordinator(apiClient: api, keyStore: deviceBKeys)
        await coordinatorB.refreshStatus(userID: userID)
        #expect(coordinatorB.state.isUnlocked == false)
        #expect(coordinatorB.activeSheet == nil)
        coordinatorB.presentUnlockIfNeeded()
        #expect(coordinatorB.activeSheet == .unlock)
        coordinatorB.activeSheet = nil
        coordinatorB.presentUnlockIfNeeded()
        #expect(coordinatorB.activeSheet == nil)

        // Wrong checksum fails before unlocking.
        var badRK = Array(originalRK)
        badRK[0] = badRK[0] == "0" ? "1" : "0"
        let badUnlock = await coordinatorB.unlockVault(
            userID: userID,
            recoveryKeyInput: String(badRK),
            syncToICloud: false
        )
        #expect(badUnlock == false)
        #expect(coordinatorB.errorMessage != nil)

        // Valid Recovery Key unlocks and recovers the identical K_user.
        let goodUnlock = await coordinatorB.unlockVault(
            userID: userID,
            recoveryKeyInput: originalRK.lowercased(),
            syncToICloud: true
        )
        #expect(goodUnlock)
        #expect(coordinatorB.state.isUnlocked)
        #expect(coordinatorB.state.isSyncedToICloud)
        let restoredMasterKey = try #require(try deviceBKeys.loadKey(for: userID)?.masterKeyData)
        #expect(restoredMasterKey == originalMasterKey)

        // 4. Rotate Recovery Key increments version to 2 and invalidates old Recovery Key.
        let rotated = await coordinatorB.rotateRecoveryKey(userID: userID)
        #expect(rotated)
        #expect(coordinatorB.state.vaultInfo?.recoveryKeyVersion == 2)
        let rotatedRK = try #require(coordinatorB.pendingRecoveryKeyDisplay)
        #expect(rotatedRK != originalRK)

        // 5. Third device cannot unlock with old RK, but unlocks with rotated RK to identical K_user.
        let deviceCKeys = InMemoryVaultKeyStore()
        let coordinatorC = VaultCoordinator(apiClient: api, keyStore: deviceCKeys)
        await coordinatorC.refreshStatus(userID: userID)
        #expect(
            await coordinatorC.unlockVault(userID: userID, recoveryKeyInput: originalRK, syncToICloud: false) == false)
        #expect(
            await coordinatorC.unlockVault(userID: userID, recoveryKeyInput: rotatedRK, syncToICloud: false) == true)
        #expect(try deviceCKeys.loadKey(for: userID)?.masterKeyData == originalMasterKey)

        // 6. Toggle iCloud Keychain sync updates stored scope cleanly.
        #expect(coordinatorC.setICloudKeychainSync(userID: userID, enabled: true))
        #expect(coordinatorC.state.isSyncedToICloud)

        // 7. Sign-out preserves iCloud-synced key; account deletion removes it.
        coordinatorC.handleSignOut(userID: userID)
        #expect(try deviceCKeys.loadKey(for: userID) != nil)
        coordinatorC.handleAccountDeleted(userID: userID)
        #expect(try deviceCKeys.loadKey(for: userID) == nil)
    }

    @Test("createVault preserves Recovery Key and falls back to local Keychain when iCloud Keychain fails")
    func createVaultFallsBackWhenICloudKeychainFails() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keyStore = InMemoryVaultKeyStore()
        keyStore.setSaveFailures(iCloud: true, local: false)

        let coordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)
        let created = await coordinator.createVault(userID: userID, syncToICloud: true)
        #expect(created)
        #expect(coordinator.pendingRecoveryKeyDisplay != nil)
        #expect(coordinator.state.isUnlocked)
        #expect(coordinator.state.isSyncedToICloud == false)
        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.noticeMessage?.localizedStandardContains("device only") == true)
        #expect(try keyStore.loadKey(for: userID)?.isSyncedToICloud == false)
    }

    @Test("createVault still exposes Recovery Key if both iCloud and local Keychain saves fail")
    func createVaultStillExposesRecoveryKeyOnKeychainFailure() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keyStore = InMemoryVaultKeyStore()
        keyStore.setSaveFailures(iCloud: true, local: true)

        let coordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)
        let created = await coordinator.createVault(userID: userID, syncToICloud: false)
        #expect(created)
        let rk = try #require(coordinator.pendingRecoveryKeyDisplay)
        #expect(coordinator.state.isUnlocked == false)
        #expect(coordinator.state.vaultInfo?.recoveryKeyVersion == 1)

        // Once Keychain is writable again, the shown Recovery Key unlocks the vault.
        keyStore.setSaveFailures(iCloud: false, local: false)
        let unlocked = await coordinator.unlockVault(userID: userID, recoveryKeyInput: rk, syncToICloud: false)
        #expect(unlocked)
        #expect(coordinator.state.isUnlocked)
    }

    @Test("unlockVault fetches fresh vault metadata after another device rotates Recovery Key")
    func unlockVaultRefreshesAfterRemoteRotation() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let deviceAKeys = InMemoryVaultKeyStore()
        let deviceBKeys = InMemoryVaultKeyStore()

        let coordinatorA = VaultCoordinator(apiClient: api, keyStore: deviceAKeys)
        #expect(await coordinatorA.createVault(userID: userID, syncToICloud: false))
        coordinatorA.clearPendingRecoveryKey()

        // Device B caches v1 metadata and dismisses unlock.
        let coordinatorB = VaultCoordinator(apiClient: api, keyStore: deviceBKeys)
        await coordinatorB.refreshStatus(userID: userID)
        #expect(coordinatorB.state.vaultInfo?.recoveryKeyVersion == 1)

        // Device A rotates Recovery Key to v2.
        #expect(await coordinatorA.rotateRecoveryKey(userID: userID))
        let rotatedRK = try #require(coordinatorA.pendingRecoveryKeyDisplay)

        // Device B unlocks with rotatedRK despite holding stale cached v1 metadata.
        #expect(await coordinatorB.unlockVault(userID: userID, recoveryKeyInput: rotatedRK, syncToICloud: false))
        #expect(coordinatorB.state.isUnlocked)
        #expect(coordinatorB.state.vaultInfo?.recoveryKeyVersion == 2)
    }

    @Test("Sign-out during in-flight refresh discards stale response")
    func signOutCancelsStaleRefresh() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let setupStore = InMemoryVaultKeyStore()
        let setupCoordinator = VaultCoordinator(apiClient: api, keyStore: setupStore)
        #expect(await setupCoordinator.createVault(userID: userID, syncToICloud: false))

        await api.setPauseNextGet(true)
        let freshStore = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: freshStore)

        let refreshTask = Task {
            await coordinator.refreshStatus(userID: userID)
        }
        await Task.yield()
        coordinator.handleSignOut(userID: userID)
        await api.resumePausedGet()
        await refreshTask.value

        #expect(coordinator.state == .unknown)
        #expect(coordinator.activeSheet == nil)
    }

    @Test("Offline device with local key stays unlocked; without local key becomes unavailable")
    func offlineBehaviorWithAndWithoutLocalKey() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        await api.setGetError(.unavailable("Offline"))

        let keyStore = InMemoryVaultKeyStore()
        let noKeyCoordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)
        await noKeyCoordinator.refreshStatus(userID: userID)
        #expect(
            noKeyCoordinator.state
                == .unavailable(
                    "The encryption vault service is unavailable right now. Check your connection and try again.")
        )
        #expect(noKeyCoordinator.activeSheet == nil)

        try keyStore.saveKey(VaultCrypto.generateMasterKey(), for: userID, syncToICloud: false)
        let withKeyCoordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)
        await withKeyCoordinator.refreshStatus(userID: userID)
        #expect(withKeyCoordinator.state == .unlocked(vault: nil, isSyncedToICloud: false))
        #expect(withKeyCoordinator.activeSheet == nil)
    }

    @Test("Concurrent rotation version conflict refreshes state cleanly")
    func concurrentRotationVersionConflictRefreshes() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keyStore = InMemoryVaultKeyStore()

        let coordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)
        #expect(await coordinator.createVault(userID: userID, syncToICloud: false))
        coordinator.clearPendingRecoveryKey()

        await api.setRotateError(.failedPrecondition("recovery key version conflict"))
        let rotated = await coordinator.rotateRecoveryKey(userID: userID)
        #expect(rotated == false)
        #expect(coordinator.errorMessage?.localizedStandardContains("Another device") == true)
    }

    @Test("createVault queues Pro paywall until setup sheet finishes dismissing")
    func createVaultProRequiredQueuesPaywallUntilDismiss() async {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        await api.setCreateError(.proRequired("Pro required for encrypted cloud sync."))
        let coordinator = VaultCoordinator(apiClient: api, keyStore: InMemoryVaultKeyStore())

        var paywallReasons: [String] = []
        coordinator.onProRequired = { reason in
            paywallReasons.append(reason)
        }
        coordinator.presentSheet(.setup)

        let created = await coordinator.createVault(userID: userID, syncToICloud: false)
        #expect(created == false)
        #expect(coordinator.activeSheet == nil)
        #expect(paywallReasons.isEmpty)

        coordinator.handleSheetDismissed()
        #expect(paywallReasons == ["Pro required for encrypted cloud sync."])
    }

    @Test("KeychainVaultKeyStore saves, loads, overwrites, and deletes local key")
    func keychainVaultKeyStoreRoundTrip() throws {
        let store = KeychainVaultKeyStore(service: "com.rustatian.reflectionread.vault.test.\(UUID().uuidString)")
        let userID = UUID().uuidString
        defer { try? store.deleteKey(for: userID, includeICloud: true) }

        #expect(try store.loadKey(for: userID) == nil)

        let key1 = VaultCrypto.generateMasterKey()
        try store.saveKey(key1, for: userID, syncToICloud: false)
        let loaded1 = try #require(try store.loadKey(for: userID.lowercased()))
        #expect(loaded1.masterKeyData == key1)
        #expect(loaded1.isSyncedToICloud == false)

        let key2 = VaultCrypto.generateMasterKey()
        try store.saveKey(key2, for: userID, syncToICloud: false)
        let loaded2 = try #require(try store.loadKey(for: userID))
        #expect(loaded2.masterKeyData == key2)

        try store.deleteKey(for: userID, includeICloud: false)
        #expect(try store.loadKey(for: userID) == nil)
    }
}
