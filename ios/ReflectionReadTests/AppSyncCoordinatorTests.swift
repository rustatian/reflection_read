import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
import UIKit
@testable import ReflectionRead

@MainActor
struct AppSyncCoordinatorTests {
    private static let testUserID = "01950000-0000-7000-8000-000000000001"
    private static let testMasterKey = Data((0..<32).map(UInt8.init))

    @Test
    func startupAppliesRenewalBeforeVaultCheckAndSkipsDuplicateGetMe() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let profile = ReaderProfile(
            id: Self.testUserID, aiConsentAt: .distantPast, entitlement: EntitlementInfo(tier: .pro, status: .active)
        )
        let client = RecordingSyncAndAiClient(pulledProfile: profile)
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            initialUserID: profile.id
        )
        await coordinator.applyAccountMetadata(ReaderProfile(id: profile.id))
        let gate = TestAsyncGate()
        async let startup: Void = coordinator.syncNow(freshProfile: profile) {
            await gate.signalStartedAndWaitToResume()
        }
        await gate.waitUntilStarted()
        let context = ModelContext(container)
        let entitlement = try? context.fetch(FetchDescriptor<LocalEntitlement>()).first
        #expect(entitlement?.tier == .pro)
        #expect(await client.calls.isEmpty)
        await gate.resume()
        await startup
        #expect(await client.calls.isEmpty)
        await coordinator.syncNow(ignoreBackoff: true)
        #expect(await client.calls == ["GetMe"])
    }

    @Test
    func pausedAccountRefreshUpdatesConsentAndSubscriptionWithoutLibraryTransfers() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ReaderProfile(
            id: Self.testUserID, aiConsentAt: nil, entitlement: EntitlementInfo(tier: .pro, status: .active)
        )
        let client = RecordingSyncAndAiClient(pulledProfile: profile)
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: AppTestVaultKeyStore(userID: profile.id, masterKey: Self.testMasterKey),
            initialUserID: profile.id, syncPreferences: defaults
        )
        await coordinator.applyAccountMetadata(ReaderProfile(id: profile.id, aiConsentAt: .distantPast))
        await coordinator.setLibrarySyncPaused(true, userID: profile.id)
        var received: ReaderProfile?
        coordinator.onProfileSynced = { received = $0 }

        await coordinator.syncNow(refreshAccountIfPaused: true)

        #expect(await client.calls == ["GetMe"])
        #expect(coordinator.isLibrarySyncPaused)
        #expect(received == profile)
        let context = ModelContext(container)
        let stored = try #require(try context.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(stored.aiConsentAt == nil)
        #expect(try context.fetch(FetchDescriptor<LocalEntitlement>()).first?.tier == .pro)
    }

    @Test(arguments: [true, false])
    func lateRefreshCannotRestoreWithdrawnConsent(paused: Bool) async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let grantedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let granted = ReaderProfile(id: Self.testUserID, aiConsentAt: grantedAt, updatedAt: grantedAt)
        let revoked = ReaderProfile(
            id: Self.testUserID, entitlement: EntitlementInfo(tier: .pro, status: .active),
            updatedAt: grantedAt.addingTimeInterval(1)
        )
        let gate = TestAsyncGate()
        let client = RecordingSyncAndAiClient(pullGate: gate, pulledProfile: granted)
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID, syncPreferences: defaults
        )
        await coordinator.applyAccountMetadata(granted)
        await coordinator.setLibrarySyncPaused(paused, userID: Self.testUserID)
        coordinator.onProfileSynced = { _ in Issue.record("A stale profile reached the session.") }

        async let refresh: Void = coordinator.syncNow(refreshAccountIfPaused: true)
        await gate.waitUntilStarted()
        await coordinator.applyAccountMetadata(revoked)
        await gate.resume()
        await refresh

        #expect(await client.calls == [paused ? "GetMe" : "PullRecords"])
        let context = ModelContext(container)
        let stored = try #require(try context.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(stored.aiConsentAt == nil)
        #expect(try context.fetch(FetchDescriptor<LocalEntitlement>()).first?.tier == .pro)
        let engine = await coordinator.resolveEngine()
        #expect(try await engine.currentCursor() == (paused ? 0 : 1))
    }

    @Test
    func accountMetadataCannotReassignAnotherReadersLibrary() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Reader"))
        try context.save()
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: AppStubAPIClient(), mediaClient: AppStubMediaClient(),
            initialUserID: Self.testUserID
        )
        await coordinator.applyAccountMetadata(ReaderProfile(id: "other"))
        await coordinator.seedInitialProfile(userID: "other", displayName: "Other")
        let engine = await coordinator.resolveEngine()
        await #expect {
            try await engine.enqueueInitialEncryptedMigration(userID: "other")
        } throws: { error in
            if case .failedPrecondition = error as? APIError { return true }
            return false
        }
        let profiles = try ModelContext(container).fetch(FetchDescriptor<LocalReaderProfile>())
        #expect(profiles.map(\.id) == [Self.testUserID])
    }

    @Test
    func localReadingRequiresOneMatchingOwner() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: AppStubAPIClient(), mediaClient: AppStubMediaClient()
        )
        let userID = Self.testUserID
        #expect(await coordinator.loadLocalProfile(userID) == nil)
        try await coordinator.prepareLocalStore(userID)
        await coordinator.applyAccountMetadata(ReaderProfile(id: userID, aiConsentAt: .distantPast))
        let local = try #require(await coordinator.loadLocalProfile(userID))
        #expect(local.id == userID)
        #expect(local.hasAIConsent == false)
        #expect(await coordinator.loadLocalProfile("other") == nil)
        await #expect {
            try await coordinator.prepareLocalStore("other")
        } throws: { error in
            if case .invalidRequest = error as? AuthError { return true }
            return false
        }
        let context = ModelContext(container)
        context.insert(LocalReaderProfile(id: "other"))
        try context.save()
        #expect(await coordinator.loadLocalProfile(userID) == nil)
        await #expect {
            try await coordinator.prepareLocalStore(userID)
        } throws: { error in
            if case .invalidRequest = error as? AuthError { return true }
            return false
        }
    }

    @Test
    func readsTheSavedLibraryFromDiskWithoutANetworkCall() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = directory.appending(path: "library.store")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bookID = UUIDv7.generate()
        let client = RecordingSyncAndAiClient()
        do {
            let container = try ModelContainerFactory.makePersistentContainer(storeURL: file)
            let coordinator = AppSyncCoordinator(
                modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient()
            )
            try await coordinator.prepareLocalStore(Self.testUserID)
            let context = ModelContext(container)
            context.insert(LocalBook(id: bookID, title: "Saved book", author: "A"))
            try context.save()
        }

        let reopened = try ModelContainerFactory.makePersistentContainer(storeURL: file)
        let reader = AppSyncCoordinator(
            modelContainer: reopened, apiClient: client, mediaClient: AppStubMediaClient()
        )
        #expect(await reader.loadLocalProfile("other") == nil)
        #expect(await reader.loadLocalProfile(Self.testUserID)?.id == Self.testUserID)
        let context = ModelContext(reopened)
        let saved = try context.fetch(FetchDescriptor<LocalBook>())
        #expect(saved.map(\.id) == [bookID])
        #expect(await client.calls.isEmpty)
    }

    @Test
    func unownedBooksCannotBeClaimedBySigningIn() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LocalBook(id: UUIDv7.generate(), title: "A private book", author: "A"))
        try context.save()
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: AppStubAPIClient(), mediaClient: AppStubMediaClient()
        )
        await #expect {
            try await coordinator.prepareLocalStore(Self.testUserID)
        } throws: { error in
            if case .invalidRequest = error as? AuthError { return true }
            return false
        }
        #expect(try context.fetchCount(FetchDescriptor<LocalBook>()) == 1)
        #expect(await coordinator.loadLocalProfile(Self.testUserID) == nil)
    }

    @Test
    func verifiedExistingSessionClaimsLegacyPlaceholderAndUnownedBooks() async throws {
        let placeholderContainer = try ModelContainerFactory.makeInMemoryContainer()
        let placeholderContext = ModelContext(placeholderContainer)
        placeholderContext.insert(LocalReaderProfile(id: "me", displayName: "Reader"))
        try placeholderContext.save()
        let placeholderCoordinator = AppSyncCoordinator(
            modelContainer: placeholderContainer, apiClient: AppStubAPIClient(), mediaClient: AppStubMediaClient()
        )
        await #expect {
            try await placeholderCoordinator.prepareLocalStore(Self.testUserID, allowLegacyOwnership: false)
        } throws: { error in
            if case .invalidRequest = error as? AuthError { return true }
            return false
        }
        try await placeholderCoordinator.prepareLocalStore(Self.testUserID, allowLegacyOwnership: true)
        #expect(await placeholderCoordinator.loadLocalProfile(Self.testUserID)?.id == Self.testUserID)
        let migratedProfiles = try ModelContext(placeholderContainer).fetch(FetchDescriptor<LocalReaderProfile>())
        #expect(migratedProfiles.map(\.id) == [Self.testUserID])
        #expect(migratedProfiles.first?.displayName == "Reader")

        let unownedContainer = try ModelContainerFactory.makeInMemoryContainer()
        let unownedContext = ModelContext(unownedContainer)
        unownedContext.insert(LocalBook(id: UUIDv7.generate(), title: "Upgraded book", author: "Author"))
        try unownedContext.save()
        let unownedCoordinator = AppSyncCoordinator(
            modelContainer: unownedContainer, apiClient: AppStubAPIClient(), mediaClient: AppStubMediaClient()
        )
        try await unownedCoordinator.prepareLocalStore(Self.testUserID, allowLegacyOwnership: true)
        #expect(await unownedCoordinator.loadLocalProfile(Self.testUserID)?.id == Self.testUserID)
        await #expect {
            try await unownedCoordinator.prepareLocalStore("other-account", allowLegacyOwnership: true)
        } throws: { error in
            if case .invalidRequest = error as? AuthError { return true }
            return false
        }
    }

    @Test
    func initialLibrarySyncQueuesSavedBooksBeforeUnlock() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LocalBook(id: UUIDv7.generate(), title: "Saved on this iPhone", author: "A"))
        try context.save()
        let client = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID
        )
        coordinator.isVaultUnlocked = { false }
        #expect(await coordinator.resolveVaultCredentials() == nil)
        #expect(await coordinator.prepareInitialSync(userID: "other") == false)
        #expect(await coordinator.prepareInitialSync(userID: Self.testUserID))
        #expect(await coordinator.prepareInitialSync(userID: Self.testUserID))
        let engine = await coordinator.resolveEngine()
        #expect(try await engine.pendingOutboxCount() == 1)
        #expect(await client.calls.isEmpty)
        coordinator.isVaultUnlocked = { true }
        #expect(await coordinator.resolveVaultCredentials()?.masterKey == Self.testMasterKey)
    }

    @Test
    func pauseSurvivesRelaunchAndPreservesLocalEditsAndKeys() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = RecordingSyncAndAiClient()
        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore, initialUserID: Self.testUserID, syncPreferences: defaults
        )
        await coordinator.setLibrarySyncPaused(true, userID: Self.testUserID)
        let mutation = AddBookMutation(id: UUIDv7.generate(), title: "Saved on this device", author: "A")
        try await coordinator.addBook(mutation, coverURLString: nil, coverUpload: nil)
        await coordinator.syncNow(ignoreBackoff: true)
        let reopened = AppSyncCoordinator(
            modelContainer: container, apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore, initialUserID: Self.testUserID, syncPreferences: defaults
        )
        #expect(reopened.isLibrarySyncPaused)
        reopened.handleVaultUnlocked(userID: Self.testUserID)
        #expect(reopened.isLibrarySyncPaused)
        await reopened.syncNow()
        #expect(await reopened.resolveVaultCredentials() == nil)
        await #expect {
            _ = try await reopened.downloadCustomCover(bookID: mutation.id, blobID: UUIDv7.generate())
        } throws: { error in
            if case .failedPrecondition = error as? APIError { return true }
            return false
        }
        #expect(await client.calls.isEmpty)
        let engine = await reopened.resolveEngine()
        #expect(try await engine.pendingOutboxCount() > 0)
        reopened.setActiveUserID("other")
        #expect(reopened.isLibrarySyncPaused == false)
        reopened.setActiveUserID(Self.testUserID)
        #expect(reopened.isLibrarySyncPaused)
        await reopened.setLibrarySyncPaused(false, userID: Self.testUserID)
        #expect(await reopened.resolveVaultCredentials()?.masterKey == Self.testMasterKey)
        await reopened.syncNow(ignoreBackoff: true)
        #expect(try await engine.pendingOutboxCount() == 0)
        #expect(await client.calls.contains("PushRecords"))
    }

    @Test
    func pausingDuringAPullKeepsTheCursorUntilResume() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let gate = TestAsyncGate()
        let client = RecordingSyncAndAiClient(pullGate: gate)
        let coordinator = AppSyncCoordinator(
            modelContainer: try ModelContainerFactory.makeInMemoryContainer(),
            apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID, syncPreferences: preferences
        )
        let engine = await coordinator.resolveEngine()
        async let sync: Void = coordinator.syncNow()
        await gate.waitUntilStarted()
        await coordinator.setLibrarySyncPaused(true, userID: Self.testUserID)
        await gate.resume()
        await sync
        #expect(try await engine.currentCursor() == 0)
        await coordinator.setLibrarySyncPaused(false, userID: Self.testUserID)
        await coordinator.syncNow()
        #expect(try await engine.currentCursor() == 1)
        #expect(await client.calls == ["PullRecords", "PullRecords"])
    }

    @Test
    func rapidPauseAndResumeSerializesCancellationBeforeNextSync() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let gate = TestAsyncGate()
        let client = RecordingSyncAndAiClient(pullGate: gate)
        let coordinator = AppSyncCoordinator(
            modelContainer: try ModelContainerFactory.makeInMemoryContainer(),
            apiClient: client, mediaClient: AppStubMediaClient(),
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID, syncPreferences: preferences
        )
        let engine = await coordinator.resolveEngine()
        async let firstSync: Void = coordinator.syncNow()
        await gate.waitUntilStarted()

        coordinator.updateLibrarySyncPaused(true, userID: Self.testUserID)
        #expect(coordinator.isLibrarySyncPaused)
        coordinator.updateLibrarySyncPaused(false, userID: Self.testUserID)
        #expect(coordinator.isLibrarySyncPaused == false)

        async let resumedSync: Void = coordinator.syncNow(ignoreBackoff: true)
        await coordinator.waitForPauseCleanup()
        await gate.resume()
        await firstSync
        await resumedSync

        #expect(try await engine.currentCursor() == 1)
        #expect(await client.calls == ["PullRecords", "PullRecords"])
    }

    @Test
    func rapidPauseResumePausePreventsStartingNewSync() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-rapid-pause-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadGate = TestAsyncGate()
        let apiClient = RecordingSyncAndAiClient(blobDownloadURLHandler: { blobID in
            SignedBlobDownloadURL(
                downloadURL: URL(string: "https://storage.example.invalid/\(blobID)")!,
                expiresAt: Date().addingTimeInterval(300)
            )
        })
        let mediaClient = AppStubMediaClient(downloadHandler: { _, _ throws(APIError) in
            await downloadGate.signalStartedAndWaitToResume()
            throw .cancelled
        })
        let coordinator = AppSyncCoordinator(
            modelContainer: try ModelContainerFactory.makeInMemoryContainer(),
            apiClient: apiClient, mediaClient: mediaClient,
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID, syncPreferences: preferences,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        let engine = await coordinator.resolveEngine()
        async let initialDownload: Void = {
            _ = try? await coordinator.downloadAvatar(userID: Self.testUserID, blobID: "blob-1")
        }()
        await downloadGate.waitUntilStarted()

        coordinator.updateLibrarySyncPaused(true, userID: Self.testUserID)
        coordinator.updateLibrarySyncPaused(false, userID: Self.testUserID)
        async let resumedSync: Void = coordinator.syncNow(ignoreBackoff: true)
        await Task.yield()
        coordinator.updateLibrarySyncPaused(true, userID: Self.testUserID)

        await downloadGate.resume()
        await initialDownload
        await resumedSync
        await coordinator.waitForPauseCleanup()

        #expect(coordinator.isLibrarySyncPaused)
        #expect(try await engine.currentCursor() == 0)
        #expect(await apiClient.calls == ["GetBlobDownloadURL"])
    }

    @Test
    func rapidPauseAndResumeDuringDownloadWaitsForCancelledDownloadCleanup() async throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Ada"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-download-resume-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let blobID = "01950000-0000-7000-8000-000000000bb1"
        let plainURL = tempDir.appending(path: "avatar-plain.jpg")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try TestImageHelpers.makeSolidJPEGData(width: 64, height: 64, color: .blue).write(to: plainURL)
        let encryptedURL = tempDir.appending(path: "avatar.enc")
        try VaultCrypto.encryptBlobFile(
            from: plainURL,
            to: encryptedURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: blobID
        )

        let downloadGate = TestAsyncGate()
        let downloadAttempts = Mutex(0)
        let apiClient = AppStubAPIClient(blobDownloadURLHandler: { requestedBlobID in
            SignedBlobDownloadURL(
                downloadURL: URL(string: "https://storage.example.invalid/\(requestedBlobID)")!,
                expiresAt: Date().addingTimeInterval(300)
            )
        })
        let mediaClient = AppStubMediaClient(downloadHandler: { _, destinationURL throws(APIError) in
            let attempt = downloadAttempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                await downloadGate.signalStartedAndWaitToResume()
                throw .cancelled
            }
            do {
                let data = try Data(contentsOf: encryptedURL)
                try data.write(to: destinationURL, options: .atomic)
            } catch {
                throw .mediaTransferFailed(500)
            }
        })
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultKeyStore: AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey),
            initialUserID: Self.testUserID,
            syncPreferences: preferences,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let firstDownload = Task {
            try await coordinator.downloadAvatar(userID: Self.testUserID, blobID: blobID)
        }
        await downloadGate.waitUntilStarted()

        coordinator.updateLibrarySyncPaused(true, userID: Self.testUserID)
        coordinator.updateLibrarySyncPaused(false, userID: Self.testUserID)
        let resumedDownload = Task {
            try await coordinator.downloadAvatar(userID: Self.testUserID, blobID: blobID)
        }
        await Task.yield()
        await downloadGate.resume()

        await #expect(throws: APIError.cancelled) {
            _ = try await firstDownload.value
        }
        let downloadedURL = try await resumedDownload.value
        #expect(FileManager.default.fileExists(atPath: downloadedURL.path))
        #expect(downloadAttempts.withLock { $0 } == 2)
    }

    @Test
    func syncNowWipesLocalStoreWhenUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(id: "01950000-0000-7000-8000-000000000901", title: "Private Book", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let coverStore = BookCoverFileStore(baseDirectory: tempDir)
        let savedCover = try coverStore.saveCustomCover(
            bookID: "01950000-0000-7000-8000-000000000901", jpegData: Data([0xFF, 0xD8]))

        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(defaultError: .unauthenticated),
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: coverStore,
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        await coordinator.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(FileManager.default.fileExists(atPath: savedCover.path) == false)
    }

    @Test
    func syncNowUnauthenticatedInvokesSessionResetAndWipesStore() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(id: "01950000-0000-7000-8000-000000000902", title: "Private Book", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-reset-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tokenStore = AppTestTokenStore(
            initialTokens: AuthTokens(
                accessToken: "jwt-access",
                refreshToken: "refresh-token",
                accessTokenExpiresAt: Date(timeIntervalSince1970: 1_800_000_900)
            )
        )
        let authClient = AppMockAuthClient()
        let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(defaultError: .unauthenticated),
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let profile = ReaderProfile(id: Self.testUserID)
        let sessionStore = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            initialState: .signedIn(profile),
            onClearLocalData: {
                await coordinator.wipeLocalData()
            }
        )
        coordinator.onUnauthenticated = { [weak sessionStore] in
            await sessionStore?.handleUnauthenticatedSession()
        }

        await coordinator.syncNow(ignoreBackoff: true)

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(sessionStore.state == .signedOut)
    }

    @Test
    func generateBookReflectionCallsStatelessAiServiceAndPersistsReflectionLocally() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000911"
        let note1ID = "01950000-0000-7000-8000-000000000912"
        let note2ID = "01950000-0000-7000-8000-000000000913"
        let answerID = "01950000-0000-7000-8000-000000000914"
        let noteDate = Date(timeIntervalSince1970: 1_800_100_000)
        let answerDate = Date(timeIntervalSince1970: 1_800_200_000)
        let recorder = RecordingSyncAndAiClient()

        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Olga", roleHeadline: "People Leader"))
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport", skillNames: ["Focus"]))
        seedContext.insert(
            LocalNote(
                id: note1ID,
                userBookID: bookID,
                kind: .text,
                content: "Deep focus creates value.",
                transcriptionStatus: .ready,
                createdAt: noteDate,
                updatedAt: noteDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: note2ID,
                userBookID: bookID,
                kind: .text,
                content: "Batch email checks twice daily.",
                transcriptionStatus: .ready,
                createdAt: noteDate.addingTimeInterval(60),
                updatedAt: noteDate.addingTimeInterval(60)
            )
        )
        seedContext.insert(
            LocalReflectAnswer(
                id: answerID,
                userBookID: bookID,
                question: "When do you protect focus?",
                answer: "Before 11 AM.",
                relatedNoteIDs: [note1ID],
                answeredAt: answerDate,
                updatedAt: answerDate
            )
        )
        seedContext.insert(
            LocalReflection(
                id: "01950000-0000-7000-8000-000000000915",
                userBookID: bookID,
                version: 1,
                status: .ready,
                whatStayed: "Focus",
                usesStructuredThemes: true,
                themes: [
                    ReflectionTheme(
                        id: "theme-keep",
                        title: "Focus blocks",
                        headline: "Protect mornings.",
                        sourceNoteIDs: [note1ID]
                    ),
                    ReflectionTheme(
                        id: "theme-update",
                        title: "Email habits",
                        headline: "Old headline.",
                        sourceNoteIDs: [note2ID]
                    ),
                ],
                sourceNoteFingerprints: [
                    note1ID: ReflectionThemeDiff.noteFingerprint(for: "Deep focus creates value."),
                    note2ID: ReflectionThemeDiff.noteFingerprint(for: "Old email note."),
                ],
                generatedAt: noteDate,
                updatedAt: noteDate
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-reflect-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let reflectionID = try await coordinator.generateBookReflection(userBookID: bookID)

        let capturedInput = try #require(await recorder.lastReflectionInput)
        #expect(capturedInput.bookTitle == "Deep Work")
        #expect(capturedInput.profile.displayName == "Olga")
        #expect(capturedInput.notes.map(\.id) == [note1ID, note2ID])
        #expect(capturedInput.notes.first?.createdAt == noteDate)
        #expect(capturedInput.notes.last?.createdAt == noteDate.addingTimeInterval(60))
        #expect(capturedInput.notes.map(\.content) == ["Deep focus creates value.", "Batch email checks twice daily."])
        #expect(capturedInput.existingThemes.count == 2)
        let keepTheme = try #require(capturedInput.existingThemes.first(where: { $0.id == "theme-keep" }))
        #expect(keepTheme.title == "Focus blocks")
        #expect(keepTheme.headline == "Protect mornings.")
        #expect(keepTheme.sourceNoteIDs == [note1ID])
        #expect(keepTheme.affected == false)
        let updateTheme = try #require(capturedInput.existingThemes.first(where: { $0.id == "theme-update" }))
        #expect(updateTheme.title == "Email habits")
        #expect(updateTheme.headline == "Old headline.")
        #expect(updateTheme.sourceNoteIDs == [note2ID])
        #expect(updateTheme.affected == true)
        #expect(capturedInput.reflectAnswers.count == 1)
        #expect(capturedInput.reflectAnswers.first?.id == answerID)
        #expect(capturedInput.reflectAnswers.first?.question == "When do you protect focus?")
        #expect(capturedInput.reflectAnswers.first?.answer == "Before 11 AM.")
        #expect(capturedInput.reflectAnswers.first?.answeredAt == answerDate)

        let readContext = ModelContext(container)
        let savedReflections = try readContext.fetch(FetchDescriptor<LocalReflection>())
        let saved = try #require(savedReflections.first(where: { $0.id == reflectionID }))
        #expect(saved.whatStayed == "Focus compounds.")
        #expect(saved.status == .ready)
        #expect(saved.usesStructuredThemes == true)
        #expect(saved.themes.count == 1)
        #expect(saved.themes.first?.id == "theme-keep")
        #expect(saved.themes.first?.title == "Focus blocks")
        #expect(saved.themes.first?.headline == "Protect mornings.")
        #expect(saved.themes.first?.sourceNoteIDs == [note1ID])
        #expect(saved.personalConnectionsAnswerID == answerID)
        #expect(
            saved.sourceNoteFingerprints[note1ID]
                == ReflectionThemeDiff.noteFingerprint(for: "Deep focus creates value.")
        )
        #expect(
            saved.sourceNoteFingerprints[note2ID]
                == ReflectionThemeDiff.noteFingerprint(for: "Batch email checks twice daily.")
        )

        #expect(capturedInput.skipSuggestedActions == true)
        let savedActions = try readContext.fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(savedActions.isEmpty)
    }

    @Test
    func buildReflectionInputEnforcesAnswerCapsFilteringAndReadyVersionSelection() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000941"
        let otherBookID = "01950000-0000-7000-8000-000000000942"
        let noteValidID = "01950000-0000-7000-8000-000000000943"
        let baseDate = Date(timeIntervalSince1970: 1_800_300_000)
        let recorder = RecordingSyncAndAiClient()

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Caps", author: "Author"))
        seedContext.insert(LocalBook(id: otherBookID, title: "Other", author: "Author"))
        seedContext.insert(
            LocalNote(
                id: noteValidID, userBookID: bookID, kind: .text, content: "Valid note.",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "note-whitespace", userBookID: bookID, kind: .text, content: "   \n ",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "note-deleted", userBookID: bookID, kind: .text, content: "Deleted note.",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate, deletedAt: baseDate
            )
        )
        seedContext.insert(
            LocalReflection(
                id: "ref-v1-ready", userBookID: bookID, version: 1, status: .ready,
                usesStructuredThemes: true,
                themes: [ReflectionTheme(id: "t-v1", title: "V1", headline: "H1", sourceNoteIDs: [noteValidID])],
                sourceNoteFingerprints: [noteValidID: ReflectionThemeDiff.noteFingerprint(for: "Valid note.")],
                generatedAt: baseDate, updatedAt: baseDate.addingTimeInterval(100)
            )
        )
        seedContext.insert(
            LocalReflection(
                id: "ref-v2-ready", userBookID: bookID, version: 2, status: .ready,
                usesStructuredThemes: true,
                themes: [ReflectionTheme(id: "t-v2-ready", title: "V2", headline: "H2", sourceNoteIDs: [noteValidID])],
                sourceNoteFingerprints: [noteValidID: ReflectionThemeDiff.noteFingerprint(for: "Valid note.")],
                generatedAt: baseDate, updatedAt: baseDate
            )
        )
        seedContext.insert(
            LocalReflection(
                id: "ref-v3-failed", userBookID: bookID, version: 3, status: .failed,
                usesStructuredThemes: true,
                themes: [ReflectionTheme(id: "t-v3", title: "V3", headline: "H3", sourceNoteIDs: [noteValidID])],
                generatedAt: baseDate, updatedAt: baseDate.addingTimeInterval(200)
            )
        )
        for index in 0..<22 {
            seedContext.insert(
                LocalReflectAnswer(
                    id: "ans-\(index < 10 ? "0" : "")\(index)",
                    userBookID: bookID,
                    question: "  Q\(index)  ",
                    answer: "  A\(index)  ",
                    answeredAt: baseDate.addingTimeInterval(Double(index * 10)),
                    updatedAt: baseDate
                )
            )
        }
        seedContext.insert(
            LocalReflectAnswer(
                id: "ans-deleted", userBookID: bookID, question: "Q?", answer: "A",
                answeredAt: baseDate.addingTimeInterval(500), updatedAt: baseDate, deletedAt: baseDate
            )
        )
        seedContext.insert(
            LocalReflectAnswer(
                id: "ans-blank", userBookID: bookID, question: "   ", answer: "Valid",
                answeredAt: baseDate.addingTimeInterval(600), updatedAt: baseDate
            )
        )
        seedContext.insert(
            LocalReflectAnswer(
                id: "ans-other-book", userBookID: otherBookID, question: "Other Q", answer: "Other A",
                answeredAt: baseDate.addingTimeInterval(700), updatedAt: baseDate
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-caps-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: recorder, aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        let savedID = try await coordinator.generateBookReflection(userBookID: bookID)
        let input = try #require(await recorder.lastReflectionInput)
        #expect(input.notes.map(\.id) == [noteValidID])
        #expect(input.existingThemes.map(\.id) == ["t-v2-ready"])
        #expect(input.reflectAnswers.count == 20)
        #expect(input.reflectAnswers.first?.id == "ans-21")
        #expect(input.reflectAnswers.first?.question == "Q21")
        #expect(input.reflectAnswers.first?.answer == "A21")
        #expect(input.reflectAnswers.last?.id == "ans-02")

        let readCtx = ModelContext(container)
        let savedRef = try #require(
            try readCtx.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == savedID })
        )
        #expect(savedRef.sourceNoteFingerprints.keys.sorted() == [noteValidID])

        // Scalar budget boundary: exact 30,000 fits with valid per-field limits; overflow stops scanning older answers.
        let budgetContainer = try ModelContainerFactory.makeInMemoryContainer()
        let budgetBookID = "01950000-0000-7000-8000-000000000944"
        let budgetCtx = ModelContext(budgetContainer)
        budgetCtx.insert(LocalBook(id: budgetBookID, title: "Budget", author: "Author"))
        budgetCtx.insert(
            LocalNote(
                id: "n-budget", userBookID: budgetBookID, kind: .text, content: "Note",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        for index in 0..<7 {
            budgetCtx.insert(
                LocalReflectAnswer(
                    id: "a-fit-\(index)", userBookID: budgetBookID,
                    question: String(repeating: "q", count: 200),
                    answer: String(repeating: "a", count: 3_800),
                    answeredAt: baseDate.addingTimeInterval(Double(100 - index)), updatedAt: baseDate
                )
            )
        }
        budgetCtx.insert(
            LocalReflectAnswer(
                id: "a-fit-exact-last", userBookID: budgetBookID,
                question: String(repeating: "q", count: 200),
                answer: String(repeating: "a", count: 1_800),
                answeredAt: baseDate.addingTimeInterval(50), updatedAt: baseDate
            )
        )
        budgetCtx.insert(
            LocalReflectAnswer(
                id: "a-breaks", userBookID: budgetBookID, question: "q", answer: "a",
                answeredAt: baseDate.addingTimeInterval(20), updatedAt: baseDate
            )
        )
        try budgetCtx.save()

        let budgetRecorder = RecordingSyncAndAiClient()
        let budgetCoordinator = AppSyncCoordinator(
            modelContainer: budgetContainer, apiClient: budgetRecorder, aiClient: budgetRecorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        _ = try await budgetCoordinator.generateBookReflection(userBookID: budgetBookID)
        let budgetInput = try #require(await budgetRecorder.lastReflectionInput)
        #expect(budgetInput.reflectAnswers.count == 8)
        #expect(budgetInput.reflectAnswers.last?.id == "a-fit-exact-last")

        // Oversized per-field values are clipped to 400 / 4,000, and overflow stops scanning older smaller answers.
        let overflowContainer = try ModelContainerFactory.makeInMemoryContainer()
        let overflowBookID = "01950000-0000-7000-8000-000000000945"
        let overflowCtx = ModelContext(overflowContainer)
        overflowCtx.insert(LocalBook(id: overflowBookID, title: "Overflow", author: "Author"))
        overflowCtx.insert(
            LocalNote(
                id: "n-overflow", userBookID: overflowBookID, kind: .text, content: "Note",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        for index in 0..<6 {
            overflowCtx.insert(
                LocalReflectAnswer(
                    id: "a-clip-\(index)", userBookID: overflowBookID,
                    question: String(repeating: "q", count: 500),
                    answer: String(repeating: "a", count: 4_500),
                    answeredAt: baseDate.addingTimeInterval(Double(100 - index)), updatedAt: baseDate
                )
            )
        }
        overflowCtx.insert(
            LocalReflectAnswer(
                id: "a-overflow-next", userBookID: overflowBookID,
                question: String(repeating: "q", count: 400),
                answer: String(repeating: "a", count: 3_500),
                answeredAt: baseDate.addingTimeInterval(20), updatedAt: baseDate
            )
        )
        overflowCtx.insert(
            LocalReflectAnswer(
                id: "a-smaller-older", userBookID: overflowBookID,
                question: "q",
                answer: "a",
                answeredAt: baseDate.addingTimeInterval(10), updatedAt: baseDate
            )
        )
        try overflowCtx.save()

        let overflowRecorder = RecordingSyncAndAiClient()
        let overflowCoordinator = AppSyncCoordinator(
            modelContainer: overflowContainer, apiClient: overflowRecorder, aiClient: overflowRecorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        _ = try await overflowCoordinator.generateBookReflection(userBookID: overflowBookID)
        let overflowInput = try #require(await overflowRecorder.lastReflectionInput)
        #expect(overflowInput.reflectAnswers.count == 6)
        #expect(overflowInput.reflectAnswers.first?.question.unicodeScalars.count == 400)
        #expect(overflowInput.reflectAnswers.first?.answer.unicodeScalars.count == 4_000)
    }

    @Test
    func generateBookReflectionCancelsOnStaleSessionAndKeepsStructuredFlagWhenEmpty() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000948"
        let seedCtx = ModelContext(container)
        seedCtx.insert(LocalBook(id: bookID, title: "Gen", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "n-gen", userBookID: bookID, kind: .text, content: "Thought",
                transcriptionStatus: .ready
            )
        )
        try seedCtx.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-gen-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseCont.yield()
            releaseCont.finish()
        }
        let staleRecorder = RecordingSyncAndAiClient(
            reflectionHandler: { _ in
                enteredCont.yield()
                enteredCont.finish()
                for await _ in releaseStream { break }
                return StatelessReflectionResult(
                    whatStayed: "Should not persist", whereStuck: "", ahaMoments: "",
                    personalConnections: "", suggestedActions: ["Should not save"], summaryShort: ""
                )
            }
        )
        let coordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: staleRecorder, aiClient: staleRecorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let task = Task {
            defer { enteredCont.finish() }
            return try await coordinator.generateBookReflection(userBookID: bookID)
        }
        var didEnter = false
        for await _ in enteredStream {
            didEnter = true
            break
        }
        if !didEnter {
            _ = try await task.value
            Issue.record("Expected generateBookReflection to enter AI handler before exiting.")
            return
        }
        await coordinator.wipeLocalData()
        releaseCont.yield()
        releaseCont.finish()

        await #expect(throws: APIError.cancelled) {
            _ = try await task.value
        }
        let wipedCtx = ModelContext(container)
        #expect(try wipedCtx.fetch(FetchDescriptor<LocalReflection>()).isEmpty)
        #expect(try wipedCtx.fetch(FetchDescriptor<LocalReflectionAction>()).isEmpty)
        #expect(try wipedCtx.fetch(FetchDescriptor<LocalOutboxEntry>()).isEmpty)

        // Empty themes still persist usesStructuredThemes == true.
        let emptyCtx = ModelContext(container)
        emptyCtx.insert(LocalBook(id: bookID, title: "Empty", author: "Author"))
        emptyCtx.insert(
            LocalNote(id: "n-empty", userBookID: bookID, kind: .text, content: "Thought", transcriptionStatus: .ready)
        )
        try emptyCtx.save()
        let emptyRecorder = RecordingSyncAndAiClient(
            reflectionHandler: { _ in
                StatelessReflectionResult(
                    whatStayed: "", whereStuck: "", ahaMoments: "", personalConnections: "",
                    suggestedActions: [], summaryShort: "", themes: []
                )
            }
        )
        let emptyCoordinator = AppSyncCoordinator(
            modelContainer: container, apiClient: emptyRecorder, aiClient: emptyRecorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )
        let emptyRefID = try await emptyCoordinator.generateBookReflection(userBookID: bookID)
        let verifyCtx = ModelContext(container)
        let emptyRef = try #require(
            try verifyCtx.fetch(FetchDescriptor<LocalReflection>()).first(where: { $0.id == emptyRefID })
        )
        #expect(emptyRef.usesStructuredThemes == true)
        #expect(emptyRef.themes.isEmpty)
    }

    @Test
    func applyAccountMetadataUpdatesConsentWithoutOverwritingEncryptedIdentityFields() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalReaderProfile(
                id: Self.testUserID,
                displayName: "Olga",
                roleHeadline: "HR Leader",
                bio: "Non-fiction reader",
                focusSkillNames: ["Leadership"]
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-meta-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: RecordingSyncAndAiClient(),
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let consented = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        await coordinator.applyAccountMetadata(consented)
        let revoked = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: nil
        )
        await coordinator.applyAccountMetadata(revoked)

        let readContext = ModelContext(container)
        let stored = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(stored.aiConsentAt == nil)
        #expect(stored.displayName == "Olga")
        #expect(stored.roleHeadline == "HR Leader")
        #expect(stored.focusSkillNames == ["Leadership"])
    }

    @Test
    func syncNowPropagatesRemoteProfileUpdatesViaOnProfileSynced() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-profile-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteRevokedProfile = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: nil
        )
        let recorder = RecordingSyncAndAiClient(pulledProfile: remoteRevokedProfile)
        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        var receivedProfile: ReaderProfile?
        coordinator.onProfileSynced = { profile in
            receivedProfile = profile
        }

        await coordinator.syncNow(ignoreBackoff: true)

        #expect(receivedProfile == remoteRevokedProfile)
    }

    @Test
    func syncNowRefreshesAccountQuotasViaGetMeWhenVaultIsAbsent() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-free-me-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let freeProfile = ReaderProfile(
            id: Self.testUserID,
            aiConsentAt: Date(timeIntervalSince1970: 1_800_000_000),
            entitlement: EntitlementInfo(tier: .free, status: .active),
            quota: QuotaInfo(
                voiceMinutesUsed: 2.5,
                voiceMinutesLimit: 5,
                reflectionsUsed: 1,
                reflectionsLimit: 2,
                insightsUsed: 1,
                insightsLimit: 2
            )
        )
        let recorder = RecordingSyncAndAiClient(pulledProfile: freeProfile)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: nil,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        var receivedProfile: ReaderProfile?
        coordinator.onProfileSynced = { profile in
            receivedProfile = profile
        }

        await coordinator.syncNow(ignoreBackoff: true)

        #expect(receivedProfile == freeProfile)
        #expect(await recorder.calls == ["GetMe"])

        let readContext = ModelContext(container)
        let storedProfile = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(storedProfile.voiceMinutesUsed == 2.5)
        #expect(storedProfile.voiceMinutesLimit == 5)
        #expect(storedProfile.reflectionsUsed == 1)
        #expect(storedProfile.reflectionsLimit == 2)
        #expect(storedProfile.insightsUsed == 1)
        #expect(storedProfile.insightsLimit == 2)
    }

    @Test
    func syncNowSkipsWhenSignedOutWithoutCallingGetMeOrUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-signedout-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var unauthenticatedCalls = 0
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(defaultError: .unauthenticated),
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: nil,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        coordinator.onUnauthenticated = {
            unauthenticatedCalls += 1
        }

        coordinator.setActiveUserID(nil)
        await coordinator.syncNow(ignoreBackoff: true)

        #expect(unauthenticatedCalls == 0)
    }

    @Test
    func updateBookProgressUpdatesInsightsPagesReadAndGenerateInsightInput() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000951"
        let now = Date()
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: now)

        let seedContext = ModelContext(container)
        seedContext.insert(
            LocalBook(
                id: bookID,
                title: "Give and Take",
                author: "Adam Grant",
                pageCount: 336,
                currentPage: 0,
                progressPercent: 0,
                status: .reading,
                startedAt: now,
                createdAt: now,
                updatedAt: now
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-pages-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let initialBooks = try container.mainContext.fetch(
            FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        let initialOverview = InsightsLocalCalculator.compute(
            books: initialBooks,
            actions: [],
            snapshot: nil,
            period: .year,
            year: currentYear,
            now: now,
            calendar: calendar
        )
        #expect(initialOverview.totals.pages == 0)
        #expect(initialOverview.totals.books == 0)

        try await coordinator.updateBook(UpdateBookMutation(id: bookID, currentPage: 214, status: .reading))

        let updatedBooks = try container.mainContext.fetch(
            FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
        let updatedBook = try #require(updatedBooks.first(where: { $0.id == bookID }))
        #expect(updatedBook.currentPage == 214)

        let updatedOverview = InsightsLocalCalculator.compute(
            books: updatedBooks,
            actions: [],
            snapshot: nil,
            period: .year,
            year: currentYear,
            now: now,
            calendar: calendar
        )
        #expect(updatedOverview.totals.pages == 214)
        #expect(updatedOverview.totals.books == 0)

        _ = try await coordinator.refreshInsights(period: .year)
        let capturedInput = try #require(await recorder.lastInsightInput)
        #expect(capturedInput.pagesRead == 214)
        #expect(capturedInput.booksRead == 0)
    }

    @Test
    func scheduleNoteSummaryPersistsDerivedSummaryWithoutModifyingOriginalContent() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000961"
        let noteID = "01950000-0000-7000-8000-000000000962"
        let originalTranscript =
            "I was reflecting on how generosity can be a strength, yet burnout happens without boundaries."
        let earlierTime = Date().addingTimeInterval(-300)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .voice,
                content: originalTranscript,
                transcriptionStatus: .ready,
                createdAt: earlierTime,
                updatedAt: earlierTime,
                contentUpdatedAt: earlierTime
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-summary-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ in
            "Giving without boundaries can lead to burnout."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: originalTranscript,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let captured = try #require(await recorder.lastSummarizeInput)
        #expect(captured.content == originalTranscript)
        #expect(captured.bookTitle == "Give and Take")

        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == originalTranscript)
        #expect(storedNote.aiSummary == "Giving without boundaries can lead to burnout.")
        #expect(storedNote.effectiveContentUpdatedAt == earlierTime)
        #expect(storedNote.updatedAt > earlierTime)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) >= 1)
    }

    @Test
    func scheduleNoteSummaryDropsStaleSummaryWhenNoteEditedInFlight() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000971"
        let noteID = "01950000-0000-7000-8000-000000000972"
        let oldContent = "Initial thought before edit."
        let editedContent = "Updated thought after edit."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: oldContent,
                aiSummary: "Initial summary.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let recorder = RecordingSyncAndAiClient { _ in
            enteredContinuation.yield()
            enteredContinuation.finish()
            for await _ in releaseStream {
                break
            }
            return "Stale summary for old content."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let summaryTask = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: oldContent,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        for await _ in enteredStream {
            break
        }

        try await coordinator.updateNote(noteID: noteID, content: editedContent)
        releaseContinuation.yield()
        releaseContinuation.finish()
        await summaryTask.value

        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == editedContent)
        #expect(storedNote.aiSummary == nil)
        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
    }

    @Test
    func scheduleNoteSummaryFailsSoftlyWhenServiceUnavailable() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000981"
        let noteID = "01950000-0000-7000-8000-000000000982"
        let content = "Keep original note untouched when AI fails."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-fail-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ throws(APIError) in
            throw .unavailable("Offline")
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Give and Take",
            bookAuthor: "Adam Grant"
        )
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.content == content)
        #expect(storedNote.aiSummary == nil)
    }

    struct ManualSummaryErrorCase: Sendable {
        let name: String
        let error: APIError
        let expectMonthlyQuotaExceeded: Bool
    }

    @Test(arguments: [
        ManualSummaryErrorCase(
            name: "monthly quota exceeded",
            error: .resourceExhausted("monthly note summary quota reached"),
            expectMonthlyQuotaExceeded: true
        ),
        ManualSummaryErrorCase(
            name: "transient service unavailable",
            error: .unavailable("Service unavailable"),
            expectMonthlyQuotaExceeded: false
        ),
    ])
    func scheduleNoteSummaryDeliversErrorToManualCallback(_ testCase: ManualSummaryErrorCase) async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000991"
        let noteID = "01950000-0000-7000-8000-000000000992"
        let content = "Short thoughts stay sharper when reviewed later."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-callback-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient { _ throws(APIError) in
            throw testCase.error
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let capturedErrors = Mutex<[APIError]>([])
        let task = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Deep Work",
            bookAuthor: "Cal Newport"
        ) { error in
            capturedErrors.withLock { $0.append(error) }
        }
        await task.value

        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)
        let receivedError = try #require(capturedErrors.withLock { $0.first })
        #expect(receivedError == testCase.error)
        #expect(receivedError.isMonthlyQuotaExceeded == testCase.expectMonthlyQuotaExceeded)
    }

    @Test
    func deleteNoteCancelsInFlightNoteSummaryAndDropsResult() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009a1"
        let noteID = "01950000-0000-7000-8000-0000000009a2"
        let content = "Temporary note deleted while summarizing."

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .text,
                content: content,
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-delete-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let recorder = RecordingSyncAndAiClient { _ in
            enteredContinuation.yield()
            enteredContinuation.finish()
            for await _ in releaseStream {
                break
            }
            return "Should never persist."
        }
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let callbackCalled = Mutex(false)
        let summaryTask = coordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: "Deep Work",
            bookAuthor: "Cal Newport"
        ) { _ in
            callbackCalled.withLock { $0 = true }
        }
        for await _ in enteredStream {
            break
        }

        try await coordinator.deleteNote(noteID: noteID)
        #expect(coordinator.summarizingNoteIDs.contains(noteID) == false)

        releaseContinuation.yield()
        releaseContinuation.finish()
        await summaryTask.value

        #expect(callbackCalled.withLock { $0 } == false)
        let storedNote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == noteID })).first
        )
        #expect(storedNote.deletedAt != nil)
        #expect(storedNote.aiSummary == nil)
    }

    @Test
    func quoteCreateUpdateDeleteAndWipePersistOfflineAndEnqueueOutbox() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009b1"
        let quoteID = "01950000-0000-7000-8000-0000000009b2"

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-quote-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let createdID = try await coordinator.createQuote(
            CreateQuoteMutation(
                id: quoteID,
                userBookID: bookID,
                text: "Generosity creates value.",
                location: "p. 112",
                note: "Initial note"
            )
        )
        #expect(createdID == quoteID)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) >= 1)

        var storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID }))
                .first
        )
        #expect(storedQuote.text == "Generosity creates value.")
        #expect(storedQuote.location == "p. 112")
        #expect(storedQuote.note == "Initial note")

        try await coordinator.updateQuote(
            UpdateQuoteMutation(
                id: quoteID,
                text: "Generosity creates value not only for others, but also for ourselves.",
                location: "p. 113",
                note: nil
            )
        )
        storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID }))
                .first
        )
        #expect(storedQuote.text == "Generosity creates value not only for others, but also for ourselves.")
        #expect(storedQuote.location == "p. 113")
        #expect(storedQuote.note == nil)

        try await coordinator.deleteQuote(quoteID: quoteID)
        storedQuote = try #require(
            try container.mainContext.fetch(FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == quoteID }))
                .first
        )
        #expect(storedQuote.deletedAt != nil)

        await coordinator.wipeLocalData()
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalQuote>()) == 0)
    }

    @Test
    func `Ask Book Notes scopes notes to book and persists exchange`() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let targetBookID = "01950000-0000-7000-8000-0000000009c1"
        let otherBookID = "01950000-0000-7000-8000-0000000009c2"
        let noteOlderID = "01950000-0000-7000-8000-0000000009d1"
        let noteNewerID = "01950000-0000-7000-8000-0000000009d2"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: targetBookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(LocalBook(id: otherBookID, title: "Other Book", author: "Other Author"))
        seedContext.insert(
            LocalNote(
                id: noteNewerID,
                userBookID: targetBookID,
                kind: .voice,
                content: "Boundaries protect givers from burnout.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(120)
            )
        )
        seedContext.insert(
            LocalNote(
                id: noteOlderID,
                userBookID: targetBookID,
                kind: .text,
                content: "Strategic giving beats transactional matching.",
                transcriptionStatus: .ready,
                createdAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d3",
                userBookID: targetBookID,
                kind: .text,
                content: "   \n ",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(180)
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d4",
                userBookID: targetBookID,
                kind: .text,
                content: "Deleted note should stay excluded.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(240),
                deletedAt: baseDate.addingTimeInterval(300)
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009d5",
                userBookID: otherBookID,
                kind: .text,
                content: "Secret note from another book.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(60)
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let questionID = "01950000-0000-7000-8000-0000000009e0"
        let threadID = "01950000-0000-7000-8000-0000000009df"
        let questionTime = Date(timeIntervalSince1970: 1_800_000_500)
        let exchange = try await coordinator.askBookNotes(
            userBookID: targetBookID,
            threadID: threadID,
            question: "  What did I say about boundaries?  ",
            questionMessageID: questionID,
            questionCreatedAt: questionTime,
            history: [StatelessChatTurnInput(role: .user, content: "Main theme?")]
        )

        #expect(exchange.threadID == threadID)
        #expect(exchange.threadTitle == "What did I say about boundaries?")
        #expect(exchange.questionMessageID == questionID)
        #expect(exchange.question == "What did I say about boundaries?")
        #expect(exchange.answerCreatedAt > exchange.questionCreatedAt)
        #expect(exchange.result.answer == "Your notes emphasize healthy boundaries for sustainable giving.")
        #expect(exchange.result.relatedNoteIDs == [noteNewerID])

        let savedThreads = try container.mainContext.fetch(FetchDescriptor<LocalAskNoteThread>())
        try #require(savedThreads.count == 1)
        #expect(savedThreads[0].id == threadID)
        #expect(savedThreads[0].userBookID == targetBookID)
        #expect(savedThreads[0].title == "What did I say about boundaries?")

        let savedMessages = try container.mainContext.fetch(
            FetchDescriptor<LocalAskNoteMessage>(sortBy: [SortDescriptor(\.createdAt, order: .forward)])
        )
        try #require(savedMessages.count == 2)
        #expect(savedMessages[0].id == questionID)
        #expect(savedMessages[0].userBookID == targetBookID)
        #expect(savedMessages[0].threadID == threadID)
        #expect(savedMessages[0].role == .user)
        #expect(savedMessages[0].text == "What did I say about boundaries?")
        #expect(savedMessages[1].id == exchange.answerMessageID)
        #expect(savedMessages[1].userBookID == targetBookID)
        #expect(savedMessages[1].threadID == threadID)
        #expect(savedMessages[1].role == .assistant)
        #expect(savedMessages[1].relatedNoteIDs == [noteNewerID])
        #expect(savedMessages[1].directQuotes == exchange.result.directQuotes)

        let outboxEntries = try container.mainContext.fetch(
            FetchDescriptor<LocalOutboxEntry>(sortBy: [SortDescriptor(\.sequenceOrder, order: .forward)])
        )
        try #require(outboxEntries.count == 3)
        #expect(outboxEntries[0].entityType == .askNoteThread)
        #expect(outboxEntries[0].entityID == threadID)
        #expect(outboxEntries[1].entityType == .askNoteMessage)
        #expect(outboxEntries[2].entityType == .askNoteMessage)

        let sentInput = try #require(await recorder.lastAskNotesInput)
        #expect(sentInput.bookTitle == "Give and Take")
        #expect(sentInput.bookAuthor == "Adam Grant")
        #expect(sentInput.question == "What did I say about boundaries?")
        #expect(sentInput.notes.map(\.id) == [noteOlderID, noteNewerID])
        #expect(sentInput.history == [StatelessChatTurnInput(role: .user, content: "Main theme?")])
    }

    @Test
    func `Ask Book Notes isolates threads, renames, adopts legacy chats, and deletes per thread`() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookA = "01950000-0000-7000-8000-0000000009a1"
        let bookB = "01950000-0000-7000-8000-0000000009a2"
        let legacyMsgBookA = "01950000-0000-7000-8000-0000000009c1"
        let legacyMsgBookB = "01950000-0000-7000-8000-0000000009c2"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookA, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(LocalBook(id: bookB, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009b1",
                userBookID: bookA,
                kind: .text,
                content: "Boundaries sustain generosity.",
                transcriptionStatus: .ready
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009b2",
                userBookID: bookB,
                kind: .text,
                content: "Deep focus blocks shallow distractions.",
                transcriptionStatus: .ready
            )
        )
        seedContext.insert(
            LocalAskNoteMessage(
                id: legacyMsgBookA,
                userBookID: bookA,
                threadID: nil,
                role: .user,
                text: "Legacy question on A"
            )
        )
        seedContext.insert(
            LocalAskNoteMessage(
                id: legacyMsgBookB,
                userBookID: bookB,
                threadID: nil,
                role: .user,
                text: "Legacy question on B"
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-books-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let threadA1 = "01950000-0000-7000-8000-0000000009d1"
        let threadB1 = "01950000-0000-7000-8000-0000000009d2"
        _ = try await coordinator.askBookNotes(userBookID: bookA, threadID: threadA1, question: "Question on A")
        _ = try await coordinator.askBookNotes(userBookID: bookB, threadID: threadB1, question: "Question on B")

        let adoptedFollowUp = try await coordinator.askBookNotes(
            userBookID: bookA,
            adoptLegacyMessages: true,
            question: "Follow-up on legacy A"
        )
        #expect(adoptedFollowUp.threadID == AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookA))
        #expect(adoptedFollowUp.threadTitle == "Legacy question on A")

        let renamedLegacyB = try await coordinator.renameAskBookNotesThread(
            userBookID: bookB,
            threadID: nil,
            title: "Named legacy chat on B"
        )
        #expect(renamedLegacyB == AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookB))

        try await coordinator.deleteAskBookNotesThread(userBookID: bookA, threadID: threadA1)

        let activeThreadsAfter = try container.mainContext.fetch(
            FetchDescriptor<LocalAskNoteThread>(predicate: #Predicate { $0.deletedAt == nil })
        )
        #expect(
            Set(activeThreadsAfter.map(\.id)) == [
                adoptedFollowUp.threadID,
                threadB1,
                renamedLegacyB,
            ]
        )
        #expect(activeThreadsAfter.first(where: { $0.id == renamedLegacyB })?.title == "Named legacy chat on B")

        let activeMessagesAfter = try container.mainContext.fetch(
            FetchDescriptor<LocalAskNoteMessage>(predicate: #Predicate { $0.deletedAt == nil })
        )
        #expect(activeMessagesAfter.count(where: { $0.threadID == threadA1 }) == 0)
        #expect(activeMessagesAfter.count(where: { $0.threadID == adoptedFollowUp.threadID }) == 3)
        #expect(activeMessagesAfter.count(where: { $0.threadID == threadB1 }) == 2)
        #expect(activeMessagesAfter.count(where: { $0.threadID == renamedLegacyB }) == 1)
    }

    @Test
    func `Ask Book Notes skips persistence on AI error`() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009a5"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009b5",
                userBookID: bookID,
                kind: .text,
                content: "Boundaries sustain generosity.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-fail-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let failingClient = RecordingSyncAndAiClient(askNotesHandler: { _ throws(APIError) in
            throw .unavailable("Upstream temporary outage")
        })
        let failingCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: failingClient,
            aiClient: failingClient,
            mediaClient: AppStubMediaClient(),
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        await #expect(throws: APIError.unavailable("Upstream temporary outage")) {
            _ = try await failingCoordinator.askBookNotes(userBookID: bookID, question: "Transient failure?")
        }
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalAskNoteThread>()) == 0)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalAskNoteMessage>()) == 0)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 0)
    }

    @Test
    func `Ask Book Notes skips persistence on session switch`() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009a6"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009b6",
                userBookID: bookID,
                kind: .text,
                content: "Boundaries sustain generosity.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-switch-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gate = TestAsyncGate()
        let switchingClient = RecordingSyncAndAiClient(askNotesHandler: { input throws(APIError) in
            await gate.signalStartedAndWaitToResume()
            return AskBookNotesResult(
                answer: "Delayed reply for \(input.question)",
                directQuotes: [],
                relatedNoteIDs: [],
                insufficientNotes: false
            )
        })
        let switchingCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: switchingClient,
            aiClient: switchingClient,
            mediaClient: AppStubMediaClient(),
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let inFlight = Task {
            try await switchingCoordinator.askBookNotes(userBookID: bookID, question: "Session switch?")
        }
        await gate.waitUntilStarted()
        switchingCoordinator.setActiveUserID("01950000-0000-7000-8000-000000000002")
        await gate.resume()

        await #expect(throws: APIError.cancelled) {
            _ = try await inFlight.value
        }
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalAskNoteThread>()) == 0)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalAskNoteMessage>()) == 0)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 0)
    }

    @Test
    func askBookNotesRejectsInvalidQuestionsMissingBooksAndEmptyNotes() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let activeBookID = "01950000-0000-7000-8000-0000000009e1"
        let deletedBookID = "01950000-0000-7000-8000-0000000009e2"
        let missingBookID = "01950000-0000-7000-8000-0000000009e3"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: activeBookID, title: "Deep Work", author: "Cal Newport"))
        seedContext.insert(LocalBook(id: deletedBookID, title: "Deleted Book", author: "Author", deletedAt: baseDate))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f1",
                userBookID: activeBookID,
                kind: .text,
                content: "   \n ",
                transcriptionStatus: .ready,
                createdAt: baseDate
            )
        )
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f2",
                userBookID: activeBookID,
                kind: .text,
                content: "Deleted note should not count.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(60),
                deletedAt: baseDate.addingTimeInterval(120)
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-err-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        await #expect(
            throws: APIError.invalidArgument(AskMyNotesValidation.ValidationError.emptyQuestion.localizedDescription)
        ) {
            _ = try await coordinator.askBookNotes(userBookID: activeBookID, question: " \n ", history: [])
        }
        await #expect(
            throws: APIError.invalidArgument(
                AskMyNotesValidation.ValidationError.questionTooLong(max: AskMyNotesValidation.maxQuestionLength)
                    .localizedDescription
            )
        ) {
            _ = try await coordinator.askBookNotes(
                userBookID: activeBookID,
                question: String(repeating: "q", count: AskMyNotesValidation.maxQuestionLength + 1),
                history: []
            )
        }
        await #expect(throws: APIError.notFound("Book not found locally.")) {
            _ = try await coordinator.askBookNotes(userBookID: missingBookID, question: "Main idea?", history: [])
        }
        await #expect(throws: APIError.notFound("Book not found locally.")) {
            _ = try await coordinator.askBookNotes(userBookID: deletedBookID, question: "Main idea?", history: [])
        }
        await #expect(throws: APIError.failedPrecondition("Add at least one note before asking questions.")) {
            _ = try await coordinator.askBookNotes(userBookID: activeBookID, question: "Main idea?", history: [])
        }
        #expect(await recorder.calls.isEmpty)
    }

    @Test
    func askBookNotesWipesLocalStoreWhenUnauthenticated() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-0000000009e9"
        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant"))
        seedContext.insert(
            LocalNote(
                id: "01950000-0000-7000-8000-0000000009f9",
                userBookID: bookID,
                kind: .text,
                content: "Protected time sustains generosity.",
                transcriptionStatus: .ready
            )
        )
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ask-unauth-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = RecordingSyncAndAiClient(
            askNotesHandler: { _ throws(APIError) in
                throw .unauthenticated
            }
        )
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        await #expect(throws: APIError.unauthenticated) {
            _ = try await coordinator.askBookNotes(
                userBookID: bookID, question: "What helps sustainability?", history: [])
        }

        let readContext = ModelContext(container)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalBook>()) == 0)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalNote>()) == 0)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalAskNoteThread>()) == 0)
        #expect(try readContext.fetchCount(FetchDescriptor<LocalAskNoteMessage>()) == 0)
    }

    @Test
    func downloadCustomCoverAndAvatarOverwriteFilesAndInvalidateCoverCache() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let overwriteBookID = "01950000-0000-7000-8000-000000000aa1"
        let freshBookID = "01950000-0000-7000-8000-000000000aa2"
        let coverBlobID = "01950000-0000-7000-8000-000000000ab1"
        let freshCoverBlobID = "01950000-0000-7000-8000-000000000ab2"
        let avatarBlobID = "01950000-0000-7000-8000-000000000ab3"

        let seedContext = ModelContext(container)
        seedContext.insert(LocalReaderProfile(id: Self.testUserID, displayName: "Ada"))
        seedContext.insert(LocalBook(id: overwriteBookID, title: "Book One", author: "Author"))
        seedContext.insert(LocalBook(id: freshBookID, title: "Book Two", author: "Author"))
        try seedContext.save()

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "sync-coord-blob-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverStore = BookCoverFileStore(baseDirectory: tempDir)
        let redJPEG = try TestImageHelpers.makeSolidJPEGData(width: 400, height: 600, color: .red)
        let blueJPEG = try TestImageHelpers.makeSolidJPEGData(width: 400, height: 600, color: .blue)

        let existingCoverURL = try coverStore.saveCustomCover(bookID: overwriteBookID, jpegData: redJPEG)
        let existingAvatarURL = try coverStore.saveAvatar(userID: Self.testUserID, jpegData: redJPEG)

        let cachedCoverBefore = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        _ = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 420)
        )
        let cachedAvatarBefore = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: existingAvatarURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: cachedCoverBefore) == .red)
        #expect(TestImageHelpers.dominantChannel(of: cachedAvatarBefore) == .red)
        #expect(coverStore.cachedCoverImage(localPath: existingCoverURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
        #expect(
            coverStore.cachedCoverImage(localPath: existingAvatarURL.path, remoteURL: nil, maxPixelSize: 162) != nil)

        let sourcePlainURL = tempDir.appending(path: "blue-plain.jpg")
        try blueJPEG.write(to: sourcePlainURL)

        let encCoverURL = tempDir.appending(path: "enc-cover.bin")
        let encFreshCoverURL = tempDir.appending(path: "enc-fresh-cover.bin")
        let encAvatarURL = tempDir.appending(path: "enc-avatar.bin")
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encCoverURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: coverBlobID
        )
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encFreshCoverURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: freshCoverBlobID
        )
        try VaultCrypto.encryptBlobFile(
            from: sourcePlainURL,
            to: encAvatarURL,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: avatarBlobID
        )

        let encryptedFilesByURL: [URL: URL] = [
            URL(string: "https://storage.example.invalid/\(coverBlobID)")!: encCoverURL,
            URL(string: "https://storage.example.invalid/\(freshCoverBlobID)")!: encFreshCoverURL,
            URL(string: "https://storage.example.invalid/\(avatarBlobID)")!: encAvatarURL,
        ]
        let apiClient = AppStubAPIClient(blobDownloadURLHandler: { blobID in
            SignedBlobDownloadURL(
                downloadURL: URL(string: "https://storage.example.invalid/\(blobID)")!,
                expiresAt: Date().addingTimeInterval(300)
            )
        })
        let mediaClient = AppStubMediaClient(encryptedFilesByURL: encryptedFilesByURL)
        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: coverStore,
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let overwrittenCoverURL = try await coordinator.downloadCustomCover(
            bookID: overwriteBookID, blobID: coverBlobID)
        #expect(overwrittenCoverURL.standardizedFileURL == existingCoverURL.standardizedFileURL)
        #expect(
            coverStore.cachedCoverImage(localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(
            coverStore.cachedCoverImage(localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 420) == nil)
        let updatedCover = try #require(
            await coverStore.loadOrFetchCoverImage(
                localPath: overwrittenCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: updatedCover) == .blue)

        let overwrittenAvatarURL = try await coordinator.downloadAvatar(userID: Self.testUserID, blobID: avatarBlobID)
        #expect(overwrittenAvatarURL.standardizedFileURL == existingAvatarURL.standardizedFileURL)
        #expect(
            coverStore.cachedCoverImage(localPath: overwrittenAvatarURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        let updatedAvatar = try #require(
            await coverStore.loadOrFetchCoverImage(
                localPath: overwrittenAvatarURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: updatedAvatar) == .blue)

        let freshCoverURL = try await coordinator.downloadCustomCover(bookID: freshBookID, blobID: freshCoverBlobID)
        let freshCover = try #require(
            await coverStore.loadOrFetchCoverImage(localPath: freshCoverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: freshCover) == .blue)

        let readContext = ModelContext(container)
        let storedFreshBook = try #require(
            try readContext.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == freshBookID })).first
        )
        #expect(storedFreshBook.customCoverLocalPath == freshCoverURL.path)
    }

    @Test
    func generateReflectQuestionBuildsBoundedPayloadAndSaveDeleteReflectAnswersSync() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let suiteName = "sync-coord-reflect-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookID = "01950000-0000-7000-8000-000000000970"
        let otherBookID = "01950000-0000-7000-8000-000000000971"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let seedCtx = ModelContext(container)
        seedCtx.insert(
            LocalBook(
                id: bookID,
                title: String(repeating: "T", count: 350),
                author: String(repeating: "A", count: 250)
            )
        )
        seedCtx.insert(LocalBook(id: otherBookID, title: "Other", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "n-early", userBookID: bookID, kind: .text, content: "Early thought",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        seedCtx.insert(
            LocalNote(
                id: "n-late", userBookID: bookID, kind: .voice, content: "Late thought",
                transcriptionStatus: .ready, createdAt: baseDate.addingTimeInterval(60), updatedAt: baseDate
            )
        )
        seedCtx.insert(
            LocalNote(
                id: "n-deleted", userBookID: bookID, kind: .text, content: "Removed",
                transcriptionStatus: .ready, createdAt: baseDate.addingTimeInterval(10), updatedAt: baseDate,
                deletedAt: baseDate
            )
        )
        try seedCtx.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-reflect-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dictationDir = tempDir.appending(path: "Dictation", directoryHint: .isDirectory)

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-reflect",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: dictationDir
        )

        coordinator.recordDismissedReflectQuestion("Dismissed Q?", for: bookID)
        coordinator.recordDismissedReflectQuestion("Other book Q?", for: otherBookID)
        coordinator.recordDismissedReflectQuestion(
            "Wrong generation Q?",
            for: bookID,
            expectedSessionGeneration: coordinator.sessionGeneration &+ 1
        )
        #expect(coordinator.dismissedReflectQuestions(for: bookID) == ["Dismissed Q?"])

        let savedAnsweredAt = baseDate.addingTimeInterval(120)
        let savedID = try await coordinator.saveReflectAnswer(
            SaveReflectAnswerMutation(
                id: "ans-1",
                userBookID: bookID,
                question: "Saved Q?",
                answer: "My personal example.",
                relatedNoteIDs: ["n-early"],
                answeredAt: savedAnsweredAt
            )
        )
        #expect(savedID == "ans-1")

        let readCtx = ModelContext(container)
        let storedAnswer = try #require(
            try readCtx.fetch(FetchDescriptor<LocalReflectAnswer>(predicate: #Predicate { $0.id == savedID })).first
        )
        #expect(storedAnswer.question == "Saved Q?")
        #expect(storedAnswer.answer == "My personal example.")
        #expect(storedAnswer.relatedNoteIDs == ["n-early"])
        #expect(storedAnswer.answeredAt == savedAnsweredAt)
        #expect(try readCtx.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 1)

        let generated = try await coordinator.generateReflectQuestion(
            userBookID: bookID,
            sessionExcludedQuestions: ["Session Q?", "  dismissed   q?  "]
        )
        #expect(generated.insufficientNotes == false)
        #expect(generated.question == "How did this idea show up this week?")

        let input = try #require(await recorder.lastReflectQuestionInput)
        #expect(input.bookTitle.unicodeScalars.count == 300)
        #expect(input.bookAuthor.unicodeScalars.count == 200)
        #expect(input.notes.map(\.id) == ["n-early", "n-late"])
        #expect(input.priorAnswers.map(\.id) == ["ans-1"])
        #expect(input.previousQuestions == ["dismissed   q?", "Session Q?", "Saved Q?"])

        try await coordinator.deleteReflectAnswer(answerID: savedID)
        let postDeleteCtx = ModelContext(container)
        let deletedAnswer = try #require(
            try postDeleteCtx.fetch(
                FetchDescriptor<LocalReflectAnswer>(predicate: #Predicate { $0.id == savedID })
            ).first
        )
        #expect(deletedAnswer.deletedAt != nil)
        // Deleting an unsynced local answer prunes its pending upsert instead of enqueueing a tombstone.
        #expect(try postDeleteCtx.fetchCount(FetchDescriptor<LocalOutboxEntry>()) == 0)

        _ = try await coordinator.generateReflectQuestion(userBookID: bookID)
        let postDeleteInput = try #require(await recorder.lastReflectQuestionInput)
        #expect(postDeleteInput.priorAnswers.isEmpty)
        #expect(postDeleteInput.previousQuestions.contains("Saved Q?") == false)

        try await coordinator.deleteBook(bookID: bookID)
        #expect(coordinator.dismissedReflectQuestions(for: bookID).isEmpty)
        #expect(coordinator.dismissedReflectQuestions(for: otherBookID) == ["Other book Q?"])

        try FileManager.default.createDirectory(at: dictationDir, withIntermediateDirectories: true)
        let strayDictation = dictationDir.appending(path: "stray.m4a")
        try Data("stray".utf8).write(to: strayDictation)

        await coordinator.wipeLocalData()
        #expect(coordinator.dismissedReflectQuestions(for: otherBookID).isEmpty)
        #expect(FileManager.default.fileExists(atPath: strayDictation.path) == false)

        coordinator.recordDismissedReflectQuestion("Late after wipe?", for: otherBookID)
        #expect(coordinator.dismissedReflectQuestions(for: otherBookID).isEmpty)
    }

    @Test
    func generateReflectQuestionEnforcesGuards50QuestionCapAndAnswerIDRules() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let suiteName = "sync-coord-reflect-edge-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-reflect-edge-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let deletedBookID = "01950000-0000-7000-8000-000000000980"
        let blankTitleBookID = "01950000-0000-7000-8000-000000000981"
        let emptyNotesBookID = "01950000-0000-7000-8000-000000000982"
        let capBookID = "01950000-0000-7000-8000-000000000983"

        let seedCtx = ModelContext(container)
        seedCtx.insert(LocalBook(id: deletedBookID, title: "Deleted", author: "A", deletedAt: baseDate))
        seedCtx.insert(LocalBook(id: blankTitleBookID, title: "   ", author: "A"))
        seedCtx.insert(LocalBook(id: emptyNotesBookID, title: "Empty", author: "A"))
        seedCtx.insert(
            LocalNote(
                id: "n-whitespace", userBookID: emptyNotesBookID, kind: .text, content: "   \n ",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        seedCtx.insert(LocalBook(id: capBookID, title: "Cap Book", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "n-cap", userBookID: capBookID, kind: .text, content: "Usable note",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        // Seed blank ID, >64-scalar colliding IDs, and multi-scalar Unicode answer content.
        let longIDPrefix = String(repeating: "a", count: 64)
        seedCtx.insert(
            LocalReflectAnswer(
                id: "   ", userBookID: capBookID, question: "Blank ID Q?", answer: "Skip me",
                answeredAt: baseDate.addingTimeInterval(200), updatedAt: baseDate
            )
        )
        seedCtx.insert(
            LocalReflectAnswer(
                id: "\(longIDPrefix)-newer", userBookID: capBookID,
                question: "Newer colliding Q?", answer: String(repeating: "e\u{0301}", count: 5),
                answeredAt: baseDate.addingTimeInterval(150), updatedAt: baseDate
            )
        )
        seedCtx.insert(
            LocalReflectAnswer(
                id: "\(longIDPrefix)-older", userBookID: capBookID,
                question: "Older colliding Q?", answer: "Duplicate clipped ID",
                answeredAt: baseDate.addingTimeInterval(140), updatedAt: baseDate
            )
        )
        for index in 1...25 {
            seedCtx.insert(
                LocalReflectAnswer(
                    id: "prior-\(index)", userBookID: capBookID,
                    question: "Prior Q \(index)?", answer: "Answer \(index)",
                    answeredAt: baseDate.addingTimeInterval(Double(100 - index)), updatedAt: baseDate
                )
            )
        }
        try seedCtx.save()

        let noAICoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            aiClient: nil,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-edge",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let nilAIError = await #expect(throws: APIError.self) {
            _ = try await noAICoordinator.generateReflectQuestion(userBookID: capBookID)
        }
        #expect(nilAIError == .unavailable("AI reflection service is not available."))

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-edge",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let missingError = await #expect(throws: APIError.self) {
            _ = try await coordinator.generateReflectQuestion(userBookID: deletedBookID)
        }
        #expect(missingError == .notFound("Book not found locally."))

        let blankTitleError = await #expect(throws: APIError.self) {
            _ = try await coordinator.generateReflectQuestion(userBookID: blankTitleBookID)
        }
        #expect(blankTitleError == .failedPrecondition("Add a book title before requesting a reflection question."))

        let emptyNotesError = await #expect(throws: APIError.self) {
            _ = try await coordinator.generateReflectQuestion(userBookID: emptyNotesBookID)
        }
        #expect(
            emptyNotesError == .failedPrecondition("Add at least one note before requesting a reflection question."))

        // Dismissed questions are recorded oldest-to-newest and prioritized newest-first after sessionExcluded.
        for index in 1...15 {
            coordinator.recordDismissedReflectQuestion("Dismissed \(index)?", for: capBookID)
        }
        let sessionCompact = String(repeating: "ą", count: 398) + " end"
        let sessionSpaced = "  " + String(repeating: "ą", count: 398) + "    END  "
        var sessionExcluded: [String] = ["   ", sessionCompact, sessionSpaced]
        for index in 1...20 {
            sessionExcluded.append("Session \(index)?")
        }

        _ = try await coordinator.generateReflectQuestion(
            userBookID: capBookID,
            sessionExcludedQuestions: sessionExcluded
        )
        let capInput = try #require(await recorder.lastReflectQuestionInput)
        #expect(capInput.previousQuestions.count == ReflectAnswerValidator.maxPreviousQuestions)
        #expect(capInput.previousQuestions.first == "Session 20?")
        #expect(capInput.previousQuestions.contains { $0.hasPrefix(String(repeating: "ą", count: 398)) })
        #expect(
            capInput.previousQuestions.count(where: { $0.hasPrefix(String(repeating: "ą", count: 398)) }) == 1
        )
        #expect(capInput.previousQuestions.contains("Dismissed 15?"))
        #expect(capInput.priorAnswers.count == ReflectAnswerValidator.maxPriorAnswers)
        #expect(capInput.priorAnswers.first?.id == longIDPrefix)
        #expect(capInput.priorAnswers.first?.question == "Newer colliding Q?")
        #expect(capInput.priorAnswers.contains(where: { $0.question == "Older colliding Q?" }) == false)

        // Pre-cancelled task does not invoke aiClient.generateReflectQuestion.
        let cancelledRecorder = RecordingSyncAndAiClient()
        let cancelledCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: cancelledRecorder,
            aiClient: cancelledRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-edge",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cancelledCoordinator.generateReflectQuestion(userBookID: capBookID)
        }
        await #expect(throws: APIError.cancelled) {
            _ = try await preCancelled.value
        }
        #expect(await cancelledRecorder.calls.contains("GenerateReflectQuestion") == false)
    }

    @Test
    func generateReflectQuestionCancelsOnStaleSession() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000975"
        let seedCtx = ModelContext(container)
        seedCtx.insert(LocalBook(id: bookID, title: "Stale Q", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "n-stale-q", userBookID: bookID, kind: .text, content: "Thought",
                transcriptionStatus: .ready
            )
        )
        try seedCtx.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-stale-q-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseCont.yield()
            releaseCont.finish()
        }
        let recorder = RecordingSyncAndAiClient(
            reflectQuestionHandler: { _ in
                enteredCont.yield()
                enteredCont.finish()
                for await _ in releaseStream { break }
                return ReflectQuestionResult(question: "Late question?", relatedNoteIDs: ["n-stale-q"])
            }
        )
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-a",
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let task = Task {
            defer { enteredCont.finish() }
            return try await coordinator.generateReflectQuestion(userBookID: bookID)
        }
        var didEnter = false
        for await _ in enteredStream {
            didEnter = true
            break
        }
        try #require(didEnter)

        coordinator.setActiveUserID("user-b")
        releaseCont.yield()
        releaseCont.finish()

        await #expect(throws: APIError.cancelled) {
            _ = try await task.value
        }

        // Non-unauthenticated error thrown after session switch converts to .cancelled.
        let (errEntered, errEnteredCont) = AsyncStream<Void>.makeStream()
        let (errRelease, errReleaseCont) = AsyncStream<Void>.makeStream()
        defer {
            errReleaseCont.yield()
            errReleaseCont.finish()
        }
        let errorRecorder = RecordingSyncAndAiClient(
            reflectQuestionHandler: { _ throws(APIError) in
                errEnteredCont.yield()
                errEnteredCont.finish()
                for await _ in errRelease { break }
                throw .consentRequired
            }
        )
        let errorCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: errorRecorder,
            aiClient: errorRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-a",
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let errorTask = Task {
            defer { errEnteredCont.finish() }
            return try await errorCoordinator.generateReflectQuestion(userBookID: bookID)
        }
        var didEnterError = false
        for await _ in errEntered {
            didEnterError = true
            break
        }
        try #require(didEnterError)

        errorCoordinator.setActiveUserID("user-b")
        errReleaseCont.yield()
        errReleaseCont.finish()

        await #expect(throws: APIError.cancelled) {
            _ = try await errorTask.value
        }

        // Post-RPC Task cancellation without switching activeUserID returns .cancelled.
        let (cancelEntered, cancelEnteredCont) = AsyncStream<Void>.makeStream()
        let (cancelRelease, cancelReleaseCont) = AsyncStream<Void>.makeStream()
        defer {
            cancelReleaseCont.yield()
            cancelReleaseCont.finish()
        }
        let cancelRecorder = RecordingSyncAndAiClient(
            reflectQuestionHandler: { _ in
                cancelEnteredCont.yield()
                cancelEnteredCont.finish()
                for await _ in cancelRelease { break }
                return ReflectQuestionResult(question: "Cancelled late?", relatedNoteIDs: ["n-stale-q"])
            }
        )
        let cancelCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: cancelRecorder,
            aiClient: cancelRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-same",
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let cancelTask = Task {
            defer { cancelEnteredCont.finish() }
            return try await cancelCoordinator.generateReflectQuestion(userBookID: bookID)
        }
        var didEnterCancel = false
        for await _ in cancelEntered {
            didEnterCancel = true
            break
        }
        try #require(didEnterCancel)

        cancelTask.cancel()
        cancelReleaseCont.yield()
        cancelReleaseCont.finish()

        await #expect(throws: APIError.cancelled) {
            _ = try await cancelTask.value
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func suggestActionOptionsBuildsBoundedPayloadAndHandlesGuardsAndCancellation() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let notesOnlyBookID = "01950000-0000-7000-8000-000000000981"
        let answersOnlyBookID = "01950000-0000-7000-8000-000000000982"
        let emptyBookID = "01950000-0000-7000-8000-000000000983"
        let blankTitleBookID = "01950000-0000-7000-8000-000000000984"
        let missingBookID = "01950000-0000-7000-8000-000000000985"
        let baseDate = Date(timeIntervalSince1970: 1_800_500_000)

        let seedCtx = ModelContext(container)
        seedCtx.insert(LocalReaderProfile(id: "user-ao", displayName: "Ada", roleHeadline: "Lead", bio: "Reads"))
        seedCtx.insert(LocalBook(id: notesOnlyBookID, title: "Notes Book", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "ao-n1", userBookID: notesOnlyBookID, kind: .text, content: "Write ideas first.",
                transcriptionStatus: .ready, createdAt: baseDate, updatedAt: baseDate
            )
        )
        // Seed 510 legacy review actions and 2 confirmed actions to verify confirmed-first ordering and 500 cap.
        for index in 0..<510 {
            seedCtx.insert(
                LocalReflectionAction(
                    id: "ao-rev-\(index)",
                    userBookID: notesOnlyBookID,
                    text: "Legacy \(index)",
                    isCompleted: false,
                    isUserEdited: false,
                    confirmationState: .needsReview,
                    sortOrder: index,
                    updatedAt: baseDate
                )
            )
        }
        seedCtx.insert(
            LocalReflectionAction(
                id: "ao-conf-1",
                userBookID: notesOnlyBookID,
                text: "Confirmed First",
                isCompleted: false,
                isUserEdited: true,
                confirmationState: .confirmed,
                sortOrder: 900,
                updatedAt: baseDate
            )
        )
        seedCtx.insert(
            LocalReflectionAction(
                id: "ao-conf-2",
                userBookID: notesOnlyBookID,
                text: "Confirmed Second",
                isCompleted: false,
                isUserEdited: true,
                confirmationState: .confirmed,
                sortOrder: 901,
                updatedAt: baseDate
            )
        )

        seedCtx.insert(LocalBook(id: answersOnlyBookID, title: "Answers Book", author: "Author"))
        seedCtx.insert(
            LocalReflectAnswer(
                id: "ao-a1",
                userBookID: answersOnlyBookID,
                question: "When did you hesitate?",
                answer: "In the weekly review.",
                answeredAt: baseDate
            )
        )
        seedCtx.insert(LocalBook(id: emptyBookID, title: "Empty Book", author: "Author"))
        seedCtx.insert(LocalBook(id: blankTitleBookID, title: "   ", author: "Author"))
        seedCtx.insert(
            LocalNote(
                id: "ao-bt-n1", userBookID: blankTitleBookID, kind: .text, content: "Thought",
                transcriptionStatus: .ready
            )
        )
        try seedCtx.save()

        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "sync-coord-ao-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suiteName = "sync-coord-ao-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = RecordingSyncAndAiClient()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: recorder,
            aiClient: recorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-ao",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        // Notes-only input orders confirmed actions before legacy items and caps at 500.
        let notesResult = try await coordinator.suggestActionOptions(userBookID: notesOnlyBookID)
        #expect(notesResult.options == ["Try one small step"])
        let notesInput = try #require(await recorder.lastActionOptionsInput)
        #expect(notesInput.profile.displayName == "Ada")
        #expect(notesInput.existingActions.count == ActionOptionValidator.maxExistingActionsForDedup)
        #expect(notesInput.existingActions.prefix(2) == ["Confirmed First", "Confirmed Second"])

        // Answers-only input succeeds without notes.
        _ = try await coordinator.suggestActionOptions(userBookID: answersOnlyBookID)
        let answersInput = try #require(await recorder.lastActionOptionsInput)
        #expect(answersInput.notes.isEmpty)
        #expect(answersInput.reflectAnswers.map(\.id) == ["ao-a1"])

        // Guard checks.
        let missingError = await #expect(throws: APIError.self) {
            _ = try await coordinator.suggestActionOptions(userBookID: missingBookID)
        }
        #expect(missingError == .notFound("Book not found locally."))

        let blankTitleError = await #expect(throws: APIError.self) {
            _ = try await coordinator.suggestActionOptions(userBookID: blankTitleBookID)
        }
        #expect(blankTitleError == .failedPrecondition("Add a book title before asking for action ideas."))

        let emptyError = await #expect(throws: APIError.self) {
            _ = try await coordinator.suggestActionOptions(userBookID: emptyBookID)
        }
        #expect(
            emptyError == .failedPrecondition("Add at least one note or saved answer before asking for action ideas.")
        )

        // Confirming a legacy action updates confirmationState and enqueues outbox entry.
        try await coordinator.updateAction(
            UpdateActionMutation(id: "ao-rev-0", confirmationState: .confirmed)
        )
        let checkCtx = ModelContext(container)
        let confirmedAction = try #require(
            try checkCtx.fetch(
                FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.id == "ao-rev-0" })
            ).first
        )
        #expect(confirmedAction.confirmationState == .confirmed)
        let outboxEntries = try checkCtx.fetch(FetchDescriptor<LocalOutboxEntry>())
        #expect(
            outboxEntries.contains {
                $0.entityTypeRaw == OutboxEntityType.action.rawValue && $0.entityID == "ao-rev-0"
            }
        )

        // Pre-cancelled task skips RPC.
        let preCancelRecorder = RecordingSyncAndAiClient()
        let preCancelCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: preCancelRecorder,
            aiClient: preCancelRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-ao",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preCancelCoordinator.suggestActionOptions(userBookID: notesOnlyBookID)
        }
        await #expect(throws: APIError.cancelled) {
            _ = try await preCancelled.value
        }
        #expect(await preCancelRecorder.calls.contains("SuggestActionOptions") == false)

        // Stale-session success, stale-session error, and post-RPC cancellation all return .cancelled.
        let switchGate = TestAsyncGate()
        let switchRecorder = RecordingSyncAndAiClient(
            actionOptionsHandler: { _ in
                await switchGate.signalStartedAndWaitToResume()
                return ActionOptionsResult(options: ["Late option"])
            }
        )
        let switchCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: switchRecorder,
            aiClient: switchRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-a",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let switchTask = Task {
            try await switchCoordinator.suggestActionOptions(userBookID: notesOnlyBookID)
        }
        await switchGate.waitUntilStarted()
        switchCoordinator.setActiveUserID("user-b")
        await switchGate.resume()
        await #expect(throws: APIError.cancelled) {
            _ = try await switchTask.value
        }

        let errGate = TestAsyncGate()
        let errRecorder = RecordingSyncAndAiClient(
            actionOptionsHandler: { _ throws(APIError) in
                await errGate.signalStartedAndWaitToResume()
                throw .consentRequired
            }
        )
        let errCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: errRecorder,
            aiClient: errRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-a",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let errTask = Task {
            try await errCoordinator.suggestActionOptions(userBookID: notesOnlyBookID)
        }
        await errGate.waitUntilStarted()
        errCoordinator.setActiveUserID("user-b")
        await errGate.resume()
        await #expect(throws: APIError.cancelled) {
            _ = try await errTask.value
        }

        let cancelGate = TestAsyncGate()
        let cancelRecorder = RecordingSyncAndAiClient(
            actionOptionsHandler: { _ in
                await cancelGate.signalStartedAndWaitToResume()
                return ActionOptionsResult(options: ["Cancelled option"])
            }
        )
        let cancelCoordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: cancelRecorder,
            aiClient: cancelRecorder,
            mediaClient: AppStubMediaClient(),
            initialUserID: "user-same",
            syncPreferences: defaults,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir),
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )
        let cancelTask = Task {
            try await cancelCoordinator.suggestActionOptions(userBookID: notesOnlyBookID)
        }
        await cancelGate.waitUntilStarted()
        cancelTask.cancel()
        await cancelGate.resume()
        await #expect(throws: APIError.cancelled) {
            _ = try await cancelTask.value
        }
    }
}

private actor RecordingSyncAndAiClient: APIClientProtocol, AiAPIClientProtocol {
    private(set) var calls: [String] = []
    private(set) var lastReflectionInput: GenerateReflectionInput?
    private(set) var lastInsightInput: GenerateInsightInput?
    private(set) var lastSummarizeInput: SummarizeNoteInput?
    private(set) var lastAskNotesInput: AskBookNotesInput?
    private(set) var lastReflectQuestionInput: GenerateReflectQuestionInput?
    private(set) var lastActionOptionsInput: SuggestActionOptionsInput?
    private let pullGate: TestAsyncGate?
    private let pulledProfile: ReaderProfile?
    private let blobDownloadURLHandler: (@Sendable (String) async throws(APIError) -> SignedBlobDownloadURL)?
    private let summarizeHandler: (@Sendable (SummarizeNoteInput) async throws(APIError) -> String)?
    private let reflectionHandler:
        (@Sendable (GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult)?
    private let askNotesHandler: (@Sendable (AskBookNotesInput) async throws(APIError) -> AskBookNotesResult)?
    private let reflectQuestionHandler:
        (@Sendable (GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult)?
    private let actionOptionsHandler:
        (@Sendable (SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult)?

    init(
        pullGate: TestAsyncGate? = nil,
        pulledProfile: ReaderProfile? = nil,
        summarizeHandler: (@Sendable (SummarizeNoteInput) async throws(APIError) -> String)? = nil,
        reflectionHandler: (@Sendable (GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult)? =
            nil,
        askNotesHandler: (@Sendable (AskBookNotesInput) async throws(APIError) -> AskBookNotesResult)? = nil,
        reflectQuestionHandler:
            (@Sendable (GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult)? = nil,
        actionOptionsHandler:
            (@Sendable (SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult)? = nil,
        blobDownloadURLHandler: (@Sendable (String) async throws(APIError) -> SignedBlobDownloadURL)? = nil
    ) {
        self.pullGate = pullGate
        self.pulledProfile = pulledProfile
        self.summarizeHandler = summarizeHandler
        self.reflectionHandler = reflectionHandler
        self.askNotesHandler = askNotesHandler
        self.reflectQuestionHandler = reflectQuestionHandler
        self.actionOptionsHandler = actionOptionsHandler
        self.blobDownloadURLHandler = blobDownloadURLHandler
    }

    func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO {
        calls.append("PushRecords")
        let now = Date()
        let committed = records.enumerated().map { index, item in
            EncryptedRecordDTO(
                recordID: item.recordID,
                version: item.version,
                ciphertext: item.ciphertext,
                updatedAt: now,
                deletedAt: item.deleted ? now : nil,
                syncSeq: Int64(index + 1)
            )
        }
        return PushRecordsResultDTO(
            nextCursor: Int64(committed.count), committed: committed, conflicts: [], serverTime: now)
    }

    func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO {
        calls.append("PullRecords")
        await pullGate?.signalStartedAndWaitToResume()
        return PullRecordsPageDTO(
            nextCursor: max(cursor, 1),
            hasMore: false,
            serverTime: Date(),
            records: [],
            profile: pulledProfile
        )
    }

    func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        throw .unavailable("unused")
    }
    func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL {
        calls.append("GetBlobDownloadURL")
        if let blobDownloadURLHandler {
            return try await blobDownloadURLHandler(blobID)
        }
        throw .unavailable("unused")
    }
    func deleteBlob(blobID: String) async throws(APIError) {}
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] { [] }
    func getMe() async throws(APIError) -> ReaderProfile {
        calls.append("GetMe")
        await pullGate?.signalStartedAndWaitToResume()
        if let pulledProfile {
            return pulledProfile
        }
        throw .unavailable("unused")
    }
    func deleteMe() async throws(APIError) {}
    func syncBilling() async throws(APIError) -> BillingSyncResult { throw .unavailable("unused") }

    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        throw .unavailable("unused")
    }

    func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult {
        calls.append("GenerateReflection")
        lastReflectionInput = input
        if let reflectionHandler {
            return try await reflectionHandler(input)
        }
        return StatelessReflectionResult(
            whatStayed: "Focus compounds.",
            whereStuck: "Context switching.",
            ahaMoments: "Deep blocks protect attention.",
            personalConnections: "Applies to morning planning.",
            suggestedActions: ["Block 90 minutes each morning"],
            summaryShort: "Protect deep work blocks.",
            themes: [
                ReflectionTheme(
                    id: "theme-keep",
                    title: "Focus blocks",
                    headline: "Protect mornings.",
                    sourceNoteIDs: input.notes.first.map { [$0.id] } ?? []
                )
            ],
            personalConnectionsAnswerID: input.reflectAnswers.first?.id
        )
    }

    func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String {
        calls.append("GenerateInsight")
        lastInsightInput = input
        return "Your reading centers on deep focus and calm execution."
    }

    func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
        ["Focus"]
    }

    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        calls.append("SummarizeNote")
        lastSummarizeInput = input
        if let summarizeHandler {
            return try await summarizeHandler(input)
        }
        return "Concise summary."
    }

    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        calls.append("AskBookNotes")
        lastAskNotesInput = input
        if let askNotesHandler {
            return try await askNotesHandler(input)
        }
        let citedID = input.notes.last?.id ?? ""
        return AskBookNotesResult(
            answer: "Your notes emphasize healthy boundaries for sustainable giving.",
            directQuotes: citedID.isEmpty
                ? []
                : [
                    AskBookNotesQuote(noteID: citedID, quote: "Boundaries protect givers from burnout.")
                ],
            relatedNoteIDs: citedID.isEmpty ? [] : [citedID],
            insufficientNotes: false
        )
    }

    func generateReflectQuestion(
        _ input: GenerateReflectQuestionInput
    ) async throws(APIError) -> ReflectQuestionResult {
        calls.append("GenerateReflectQuestion")
        lastReflectQuestionInput = input
        if let reflectQuestionHandler {
            return try await reflectQuestionHandler(input)
        }
        return ReflectQuestionResult(
            question: "How did this idea show up this week?",
            relatedNoteIDs: input.notes.first.map { [$0.id] } ?? [],
            insufficientNotes: false
        )
    }

    func suggestActionOptions(_ input: SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult {
        calls.append("SuggestActionOptions")
        lastActionOptionsInput = input
        if let actionOptionsHandler {
            return try await actionOptionsHandler(input)
        }
        return ActionOptionsResult(options: ["Try one small step"], insufficientNotes: false)
    }
}
