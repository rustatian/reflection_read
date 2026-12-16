import Foundation
import ReflectionReadCore
import Synchronization
import Testing
@testable import ReflectionRead

private final class InMemoryVaultKeyStore: VaultSetupKeyStore, Sendable {
    private struct Storage {
        var localKeys: [String: Data] = [:]
        var iCloudKeys: [String: Data] = [:]
        var recovery: [String: VaultRecoveryRecord] = [:]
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

    func loadRecovery(for userID: String) throws(VaultError) -> VaultRecoveryRecord? {
        storage.withLock { $0.recovery[userID.lowercased()] }
    }

    func saveRecovery(_ record: VaultRecoveryRecord, for userID: String) throws(VaultError) {
        try storage.withLock { state throws(VaultError) in
            guard !state.failLocalSave else { throw .keychainFailure(-25308) }
            state.recovery[userID.lowercased()] = record
        }
    }

    func deleteRecovery(for userID: String) throws(VaultError) {
        storage.withLock { $0.recovery[userID.lowercased()] = nil }
    }

    func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey? {
        storage.withLock { state in
            let key = userID.lowercased()
            if let synced = state.iCloudKeys[key] {
                return VaultStoredKey(masterKeyData: synced, isSyncedToICloud: true)
            }
            if let local = state.localKeys[key] {
                return VaultStoredKey(masterKeyData: local, isSyncedToICloud: false)
            }
            return nil
        }
    }

    func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError) {
        try storage.withLock { state throws(VaultError) in
            if syncToICloud && state.failICloudSave {
                throw .keychainFailure(-34018)
            }
            if !syncToICloud && state.failLocalSave {
                throw .keychainFailure(-25308)
            }
            let key = userID.lowercased()
            if syncToICloud {
                state.iCloudKeys[key] = masterKeyData
                state.localKeys.removeValue(forKey: key)
            } else {
                state.localKeys[key] = masterKeyData
            }
        }
    }

    func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError) {
        storage.withLock { state in
            let key = userID.lowercased()
            state.localKeys.removeValue(forKey: key)
            if includeICloud {
                state.iCloudKeys.removeValue(forKey: key)
            }
        }
    }
}

private actor MockVaultAPIClient: VaultAPIClientProtocol {
    var storedVault: UserVaultInfo?
    var getError: APIError?
    var createError: APIError?
    var rotateError: APIError?
    var getGate: TestAsyncGate?
    var loseResponse = false
    var competingVault: UserVaultInfo?

    func loseCreateResponse() {
        loseResponse = true
    }

    func raceCreation(with other: UserVaultInfo) {
        competingVault = other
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

    func pauseNextGet(at gate: TestAsyncGate) {
        getGate = gate
    }

    func getVault() async throws(APIError) -> UserVaultInfo {
        if let gate = getGate {
            getGate = nil
            await gate.signalStartedAndWaitToResume()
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
        if let competingVault {
            storedVault = competingVault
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
        if loseResponse {
            getError = .unavailable("Offline")
            throw .unavailable("Lost response")
        }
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
    @Test("Create, restore on fresh device, rotate key, and delete account")
    func fullVaultLifecycle() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let deviceAKeys = InMemoryVaultKeyStore()

        // 1. Fresh account sees needsSetup.
        let coordinatorA = VaultCoordinator(apiClient: api, keyStore: deviceAKeys)
        await coordinatorA.refreshStatus(userID: userID)
        #expect(coordinatorA.state == .needsSetup)

        // 2. The manual path activates the key after confirmation.
        let created = await coordinatorA.createVault(userID: userID, syncToICloud: false)
        #expect(created)
        #expect(coordinatorA.state.isUnlocked == false)
        #expect(try deviceAKeys.loadKey(for: userID) == nil)
        #expect(await coordinatorA.confirmManualSetup(userID: userID))
        #expect(coordinatorA.state.isUnlocked)
        #expect(coordinatorA.state.isSyncedToICloud == false)
        let originalRK = try #require(coordinatorA.pendingRecoveryKeyDisplay)
        let originalMasterKey = try #require(try deviceAKeys.loadKey(for: userID)?.masterKeyData)

        coordinatorA.clearPendingRecoveryKey()
        #expect(coordinatorA.pendingRecoveryKeyDisplay == nil)

        // 3. Wait for a user request before showing manual recovery.
        let deviceBKeys = InMemoryVaultKeyStore()
        let coordinatorB = VaultCoordinator(apiClient: api, keyStore: deviceBKeys)
        await coordinatorB.refreshStatus(userID: userID)
        #expect(coordinatorB.state.isUnlocked == false)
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

        // 6. Sign-out preserves synchronized keys. Account deletion removes them.
        coordinatorB.handleSignOut(userID: userID)
        #expect(try deviceBKeys.loadKey(for: userID) != nil)
        #expect(try deviceBKeys.loadRecovery(for: userID) == nil)
        coordinatorB.handleAccountDeleted(userID: userID)
        #expect(try deviceBKeys.loadKey(for: userID) == nil)
    }

    @Test("Automatic setup keeps the code off screen and checks for rotation on another device")
    func automaticSetupAndRemoteRotation() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let first = VaultCoordinator(apiClient: api, keyStore: keys)
        #expect(await first.enableAutomaticSync(userID: userID))
        #expect(first.pendingRecoveryKeyDisplay == nil)
        #expect(first.hasSavedRecoveryCode)
        #expect(first.hasPendingSetup == false)
        #expect(try keys.loadKey(for: userID)?.isSyncedToICloud == true)
        let code = try #require(await first.recoveryCode(userID: userID))

        let other = VaultCoordinator(apiClient: api, keyStore: InMemoryVaultKeyStore())
        #expect(await other.unlockVault(userID: userID, recoveryKeyInput: code, syncToICloud: false))
        #expect(await other.rotateRecoveryKey(userID: userID))
        #expect(await first.recoveryCode(userID: userID) == nil)
        #expect(first.hasSavedRecoveryCode == false)
        #expect(try keys.loadRecovery(for: userID) == nil)
    }

    @Test("A saved code can restore a missing Keychain key only after a fresh server check")
    func restoreWithoutSynchronizedKey() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let first = VaultCoordinator(apiClient: api, keyStore: keys)
        try #require(await first.enableAutomaticSync(userID: userID))
        let original = try #require(try keys.loadKey(for: userID))
        try keys.deleteKey(for: userID, includeICloud: true)

        let reopened = VaultCoordinator(apiClient: api, keyStore: keys)
        await reopened.refreshStatus(userID: userID)
        #expect(reopened.hasSavedRecoveryCode)
        await api.setGetError(.unavailable("Offline"))
        #expect(await reopened.recoveryCode(userID: userID) == nil)
        await api.setGetError(nil)

        let code = try #require(await reopened.recoveryCode(userID: userID))
        #expect(reopened.state.isUnlocked == false)
        #expect(try keys.loadKey(for: userID) == nil)
        #expect(await reopened.unlockVault(userID: userID, recoveryKeyInput: code, syncToICloud: false))
        #expect(try keys.loadKey(for: userID)?.masterKeyData == original.masterKeyData)

        try keys.saveKey(VaultCrypto.generateMasterKey(), for: userID, syncToICloud: false)
        #expect(await reopened.recoveryCode(userID: userID) == nil)
    }

    @Test("An interrupted registration resumes with the same envelope and no early sync credentials")
    func resumeInterruptedSetup() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        await api.loseCreateResponse()
        let first = VaultCoordinator(apiClient: api, keyStore: keys)
        #expect(await first.enableAutomaticSync(userID: userID) == false)
        let registered = try #require(await api.storedVault)
        #expect(try keys.loadKey(for: userID) == nil)
        first.handleSignOut(userID: userID)

        await api.setGetError(nil)
        let resumed = VaultCoordinator(apiClient: api, keyStore: keys)
        await resumed.refreshStatus(userID: userID)
        #expect(resumed.hasPendingSetup)
        #expect(resumed.hasSavedRecoveryCode == false)
        #expect(await resumed.recoveryCode(userID: userID) == nil)
        #expect(resumed.state == .needsSetup)
        #expect(await resumed.enableAutomaticSync(userID: userID))
        let code = try #require(await resumed.recoveryCode(userID: userID))
        let master = try VaultCrypto.unwrapMasterKey(
            registered.wrappedMasterKey,
            with: RecoveryKey(parsing: code),
            userID: userID,
            recoverySalt: registered.recoverySalt
        )
        #expect(try keys.loadKey(for: userID)?.masterKeyData == master)
    }

    @Test("Restart finishes setup only when the pending code unlocks the stored key", arguments: [false, true])
    func resumeAfterSavingKey(matchingKey: Bool) async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let setup = VaultCoordinator(apiClient: api, keyStore: keys)
        try #require(await setup.createVault(userID: userID, syncToICloud: false))
        let staged = try #require(try keys.loadRecovery(for: userID))
        let master = try matchingKey ? staged.masterKey(for: userID) : VaultCrypto.generateMasterKey()
        try keys.saveKey(master, for: userID, syncToICloud: true)

        let resumed = VaultCoordinator(apiClient: api, keyStore: keys)
        var created: [String] = []
        resumed.onVaultCreated = { created.append($0) }
        await resumed.refreshStatus(userID: userID)
        await resumed.refreshStatus(userID: userID)

        #expect(resumed.state.isUnlocked == matchingKey)
        #expect(resumed.hasSavedRecoveryCode == matchingKey)
        #expect(try keys.loadRecovery(for: userID)?.isPending == !matchingKey)
        #expect(created == (matchingKey ? [userID] : []))
        #expect(resumed.pendingRecoveryKeyDisplay == nil)
        if matchingKey {
            #expect(resumed.state.isSyncedToICloud)
            #expect(resumed.hasPendingSetup == false)
            #expect(await resumed.recoveryCode(userID: userID) != nil)
        }
    }

    @Test("A failed initial upload queue leaves a recoverable setup after restart")
    func resumeAfterMigrationFailure() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let setup = VaultCoordinator(apiClient: api, keyStore: keys)
        setup.prepareInitialSync = { _ in false }
        #expect(await setup.enableAutomaticSync(userID: userID) == false)
        #expect(setup.state.isUnlocked == false)
        #expect(try keys.loadRecovery(for: userID)?.isPending == true)

        let resumed = VaultCoordinator(apiClient: api, keyStore: keys)
        var prepared: [String] = []
        resumed.prepareInitialSync = { id in
            prepared.append(id)
            return true
        }
        await resumed.refreshStatus(userID: userID)
        await resumed.refreshStatus(userID: userID)
        #expect(prepared == [userID])
        #expect(resumed.state.isUnlocked)
        #expect(try keys.loadRecovery(for: userID)?.isPending == false)
    }

    @Test("A failed final recovery save keeps setup available for retry")
    func failedFinalSave() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        var created: [String] = []
        coordinator.onVaultCreated = { created.append($0) }
        try #require(await coordinator.createVault(userID: userID, syncToICloud: false))
        keys.setSaveFailures(local: true)
        #expect(await coordinator.enableAutomaticSync(userID: userID) == false)
        #expect(try keys.loadKey(for: userID) != nil)
        #expect(try keys.loadRecovery(for: userID)?.isPending == true)
        #expect(created.isEmpty)
        #expect(coordinator.hasSavedRecoveryCode == false)

        keys.setSaveFailures()
        await api.setGetError(.unavailable("Offline"))
        await coordinator.retryUnavailableVault(userID: userID)
        #expect(coordinator.state.isUnlocked == false)
        #expect(created.isEmpty)
        await api.setGetError(nil)
        await coordinator.retryUnavailableVault(userID: userID)
        #expect(coordinator.state.isUnlocked)
        #expect(coordinator.hasSavedRecoveryCode)
        #expect(created == [userID])
    }

    @Test("A competing vault wins without exposing the staged credentials")
    func competingRegistration() async throws {
        let userID = UUID().uuidString
        let otherAPI = MockVaultAPIClient()
        let otherKeys = InMemoryVaultKeyStore()
        let other = VaultCoordinator(apiClient: otherAPI, keyStore: otherKeys)
        #expect(await other.enableAutomaticSync(userID: userID))
        let remote = try #require(await otherAPI.storedVault)
        let api = MockVaultAPIClient()
        await api.raceCreation(with: remote)
        let keys = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        #expect(await coordinator.enableAutomaticSync(userID: userID) == false)
        #expect(coordinator.state == .needsUnlock(remote))
        #expect(coordinator.activeSheet == nil)
        #expect(try keys.loadKey(for: userID) == nil)
        #expect(try keys.loadRecovery(for: userID) == nil)
        let key = try #require(try otherKeys.loadKey(for: userID)?.masterKeyData)
        try keys.saveKey(key, for: userID, syncToICloud: true)
        #expect(await coordinator.retryKeychainUnlock(userID: userID))
        #expect(coordinator.state.isUnlocked)
    }

    @Test("Setup stops before registration if secure staging fails")
    func rejectFailedStaging() async throws {
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        keys.setSaveFailures(local: true)
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        #expect(await coordinator.enableAutomaticSync(userID: UUID().uuidString) == false)
        #expect(await api.storedVault == nil)
        #expect(coordinator.errorMessage != nil)
    }

    @Test("A failed iCloud save requires manual confirmation before activation")
    func explicitDeviceOnlyFallback() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        keys.setSaveFailures(iCloud: true)
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        var created: [String] = []
        coordinator.onVaultCreated = { created.append($0) }
        #expect(await coordinator.enableAutomaticSync(userID: userID) == false)
        #expect(coordinator.hasPendingSetup)
        #expect(coordinator.pendingRecoveryKeyDisplay == nil)
        #expect(try keys.loadKey(for: userID) == nil)

        #expect(await coordinator.createVault(userID: userID, syncToICloud: false))
        #expect(coordinator.pendingRecoveryKeyDisplay != nil)
        #expect(created.isEmpty)
        #expect(try keys.loadKey(for: userID) == nil)
        #expect(await coordinator.confirmManualSetup(userID: userID))
        #expect(created == [userID])
        #expect(try keys.loadKey(for: userID)?.isSyncedToICloud == false)
    }

    @Test("unlockVault fetches fresh vault metadata after another device rotates Recovery Key")
    func unlockVaultRefreshesAfterRemoteRotation() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let deviceAKeys = InMemoryVaultKeyStore()
        let deviceBKeys = InMemoryVaultKeyStore()

        let coordinatorA = VaultCoordinator(apiClient: api, keyStore: deviceAKeys)
        #expect(await coordinatorA.enableAutomaticSync(userID: userID))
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

    @Test("Waiting ends after the automatic retries or a failed manual retry", arguments: [false, true])
    func finishWaitingForKey(manual: Bool) async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let sourceKeys = InMemoryVaultKeyStore()
        let source = VaultCoordinator(apiClient: api, keyStore: sourceKeys)
        try #require(await source.enableAutomaticSync(userID: userID))
        let masterKey = try #require(try sourceKeys.loadKey(for: userID)?.masterKeyData)

        let keys = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        await coordinator.refreshStatus(userID: userID)
        #expect(await coordinator.retryKeychainUnlock(userID: userID) == false)
        #expect(coordinator.hasFinishedWaitingForKey == false)
        if manual {
            #expect(await coordinator.retryKeychainUnlock(userID: userID, manual: true) == false)
        } else {
            coordinator.finishWaitingForKey()
        }
        #expect(coordinator.hasFinishedWaitingForKey)
        #expect(coordinator.state.isUnlocked == false)
        #expect(coordinator.activeSheet == nil)
        try keys.saveKey(masterKey, for: userID, syncToICloud: true)
        #expect(await coordinator.retryKeychainUnlock(userID: userID))
        coordinator.finishWaitingForKey()
        #expect(coordinator.hasFinishedWaitingForKey == false)
        #expect(coordinator.state.isUnlocked)
    }

    @Test("Retry after an outage requests an initial pull when the key arrives")
    func unavailableRetryStartsSync() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        var unlocked: [String] = []
        coordinator.onVaultUnlocked = { unlocked.append($0) }
        await api.setGetError(.unavailable("Offline"))
        await coordinator.refreshStatus(userID: userID)
        await coordinator.retryUnavailableVault(userID: userID)
        #expect(unlocked.isEmpty)

        await api.setGetError(nil)
        let other = VaultCoordinator(apiClient: api, keyStore: keys)
        try #require(await other.enableAutomaticSync(userID: userID))
        await coordinator.retryUnavailableVault(userID: userID)
        #expect(coordinator.state.isUnlocked)
        #expect(unlocked == [userID])
    }

    @Test("Refresh accepts a Keychain item that arrives during GetVault")
    func delayedKeychainDelivery() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let masterKey = VaultCrypto.generateMasterKey()
        let wrapped = try VaultCrypto.wrapMasterKey(masterKey, with: .generate(), userID: userID)
        _ = try await api.createVault(
            vaultVersion: VaultCrypto.currentVaultVersion,
            kdfID: VaultCrypto.kdfIDHKDFSHA256V1,
            recoverySalt: wrapped.recoverySalt,
            wrappedMasterKey: wrapped.wrappedMasterKey
        )
        let gate = TestAsyncGate()
        await api.pauseNextGet(at: gate)
        let keys = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        let refresh = Task { await coordinator.refreshStatus(userID: userID) }
        await gate.waitUntilStarted()
        try keys.saveKey(masterKey, for: userID, syncToICloud: true)
        await gate.resume()
        await refresh.value
        #expect(coordinator.state.isUnlocked)
        #expect(coordinator.activeSheet == nil)
    }

    @Test("Sign-out during in-flight refresh discards stale response")
    func signOutCancelsStaleRefresh() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let setupStore = InMemoryVaultKeyStore()
        let setupCoordinator = VaultCoordinator(apiClient: api, keyStore: setupStore)
        #expect(await setupCoordinator.enableAutomaticSync(userID: userID))

        let gate = TestAsyncGate()
        await api.pauseNextGet(at: gate)
        let freshStore = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: freshStore)

        let refreshTask = Task {
            await coordinator.refreshStatus(userID: userID)
        }
        await gate.waitUntilStarted()
        coordinator.handleSignOut(userID: userID)
        await gate.resume()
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
                    "Library sync is unavailable. Check your connection and try again.")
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
        #expect(await coordinator.enableAutomaticSync(userID: userID))

        await api.setRotateError(.failedPrecondition("recovery key version conflict"))
        let rotated = await coordinator.rotateRecoveryKey(userID: userID)
        #expect(rotated == false)
        #expect(coordinator.errorMessage?.localizedStandardContains("Another device") == true)
    }

    @Test("createVault queues Pro paywall until setup sheet finishes dismissing")
    func createVaultProRequiredQueuesPaywallUntilDismiss() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        await api.setCreateError(.proRequired("Pro required for encrypted cloud sync."))
        let keyStore = InMemoryVaultKeyStore()
        let coordinator = VaultCoordinator(apiClient: api, keyStore: keyStore)

        var paywallReasons: [String] = []
        coordinator.onProRequired = { reason in
            paywallReasons.append(reason)
        }
        coordinator.presentSheet(.setup)

        let created = await coordinator.createVault(userID: userID, syncToICloud: false)
        #expect(created == false)
        #expect(coordinator.activeSheet == nil)
        #expect(coordinator.hasPendingSetup == false)
        #expect(try keyStore.loadRecovery(for: userID) == nil)
        #expect(paywallReasons.isEmpty)

        coordinator.handleSheetDismissed()
        #expect(paywallReasons == ["Pro required for encrypted cloud sync."])
    }

    @Test("Overlapping refreshStatus calls do not cancel pending setup or duplicate migration")
    func overlappingRefreshStatusRunsInitialSyncOnce() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let keys = InMemoryVaultKeyStore()
        let setup = VaultCoordinator(apiClient: api, keyStore: keys)
        try #require(await setup.createVault(userID: userID, syncToICloud: false))
        let staged = try #require(try keys.loadRecovery(for: userID))
        try keys.saveKey(try staged.masterKey(for: userID), for: userID, syncToICloud: true)

        let gate = TestAsyncGate()
        await api.pauseNextGet(at: gate)

        let coordinator = VaultCoordinator(apiClient: api, keyStore: keys)
        var preparedCount = 0
        coordinator.prepareInitialSync = { _ in
            preparedCount += 1
            return true
        }

        async let firstRefresh: Void = coordinator.refreshStatus(userID: userID)
        await gate.waitUntilStarted()
        await coordinator.refreshStatus(userID: userID)
        await gate.resume()
        await firstRefresh

        #expect(preparedCount == 1)
        #expect(coordinator.state.isUnlocked)
        #expect(try keys.loadRecovery(for: userID)?.isPending == false)
    }

    @Test
    func recoveryRecordIsSeparateFromActiveCredentials() throws {
        let store = KeychainVaultKeyStore(service: "com.rustatian.reflectionread.vault.test.\(UUID().uuidString)")
        let userID = UUID().uuidString
        defer {
            try? store.deleteRecovery(for: userID)
            try? store.deleteKey(for: userID, includeICloud: false)
        }
        let master = VaultCrypto.generateMasterKey()
        var record = try VaultRecoveryRecord(masterKey: master, userID: userID, version: 1, isPending: true)
        try store.saveRecovery(record, for: userID)
        #expect(try store.loadKey(for: userID) == nil)
        #expect(try store.loadRecovery(for: UUID().uuidString) == nil)
        let staged = try #require(try store.loadRecovery(for: userID))
        #expect(staged.isPending)
        #expect(try staged.masterKey(for: userID) == master)

        try store.saveKey(master, for: userID, syncToICloud: false)
        record.isPending = false
        try store.saveRecovery(record, for: userID)
        #expect(try store.loadRecovery(for: userID)?.isPending == false)
        try store.deleteRecovery(for: userID)
        #expect(try store.loadRecovery(for: userID) == nil)
        #expect(try store.loadKey(for: userID)?.masterKeyData == master)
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

    @Test("Synced iCloud key takes precedence over a prior local unlock copy")
    func syncedICloudKeyTakesPrecedenceOverLocalCopy() async throws {
        let userID = UUID().uuidString
        let api = MockVaultAPIClient()
        let deviceAKeys = InMemoryVaultKeyStore()
        let deviceA = VaultCoordinator(apiClient: api, keyStore: deviceAKeys)
        try #require(await deviceA.enableAutomaticSync(userID: userID))
        let recoveryCode = try #require(await deviceA.recoveryCode(userID: userID))
        let syncedKey = try #require(try deviceAKeys.loadKey(for: userID)?.masterKeyData)

        let deviceBKeys = InMemoryVaultKeyStore()
        let deviceB = VaultCoordinator(apiClient: api, keyStore: deviceBKeys)
        await deviceB.refreshStatus(userID: userID)
        #expect(await deviceB.unlockVault(userID: userID, recoveryKeyInput: recoveryCode, syncToICloud: false))
        #expect(deviceB.state.isSyncedToICloud == false)

        try deviceBKeys.saveKey(syncedKey, for: userID, syncToICloud: true)
        await deviceB.refreshStatus(userID: userID)
        #expect(deviceB.state.isSyncedToICloud)
    }
}
