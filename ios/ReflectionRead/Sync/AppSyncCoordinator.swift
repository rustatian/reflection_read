import Foundation
import Network
import Observation
import OSLog
import ReflectionReadCore
import SwiftData
import Synchronization

@MainActor
@Observable
final class AppSyncCoordinator {
    static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "AppSyncCoordinator"
    )

    private(set) var isSyncPausedForPro = false
    private(set) var summarizingNoteIDs: Set<String> = []
    var onUnauthenticated: (@MainActor () async -> Void)?
    var onProfileSynced: (@MainActor (ReaderProfile) -> Void)?

    let modelContainer: ModelContainer
    let apiClient: any APIClientProtocol
    let aiClient: (any AiAPIClientProtocol)?
    let mediaClient: any MediaTransferClientProtocol
    let speechTranscriber: any OnDeviceSpeechTranscribing
    let coverFileStore: BookCoverFileStore
    let voiceAudioFileStore: VoiceAudioFileStore

    private let vaultKeyStore: (any VaultKeyStore)?
    private let activeUserID = Mutex<String?>(nil)
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var backgroundSyncTasks: [UUID: Task<Void, Never>] = [:]
    var inFlightBlobDownloads: [String: Task<URL, Error>] = [:]
    var inFlightNoteSummaries: [String: Task<Void, Never>] = [:]
    var noteSummaryTokens: [String: UInt64] = [:]
    var nextNoteSummaryToken: UInt64 = 0
    private(set) var sessionGeneration: UInt64 = 0

    init(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        aiClient: (any AiAPIClientProtocol)? = nil,
        mediaClient: any MediaTransferClientProtocol,
        vaultKeyStore: (any VaultKeyStore)? = nil,
        initialUserID: String? = nil,
        speechTranscriber: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared,
        coverFileStore: BookCoverFileStore = .shared,
        voiceAudioFileStore: VoiceAudioFileStore = .shared
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.aiClient = aiClient ?? (apiClient as? any AiAPIClientProtocol)
        self.mediaClient = mediaClient
        self.vaultKeyStore = vaultKeyStore
        self.speechTranscriber = speechTranscriber
        self.coverFileStore = coverFileStore
        self.voiceAudioFileStore = voiceAudioFileStore
        if let initialUserID {
            self.activeUserID.withLock { $0 = initialUserID }
        }
    }

    var hasActiveUser: Bool {
        activeUserID.withLock { userID in
            guard let userID else { return false }
            return !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func setActiveUserID(_ userID: String?) {
        let previous = activeUserID.withLock { current -> String? in
            let old = current
            current = userID
            return old
        }
        if previous != userID || userID == nil {
            sessionGeneration &+= 1
        }
        if userID == nil {
            cancelAllBackgroundSyncs()
            cancelAllNoteSummaries()
        }
    }

    func startMonitoring() {
        guard monitorTask == nil else { return }

        let (stream, continuation) = AsyncStream.makeStream(
            of: Bool.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(path.status == .satisfied)
        }
        let queue = DispatchQueue(label: "com.rustatian.reflectionread.network-monitor")
        monitor.start(queue: queue)
        continuation.onTermination = { _ in
            monitor.cancel()
        }

        monitorTask = Task { [weak self] in
            var hasSeenInitialPath = false
            var wasSatisfied = false
            for await isSatisfied in stream {
                guard let self, !Task.isCancelled else { break }
                if hasSeenInitialPath && isSatisfied && !wasSatisfied {
                    await self.syncNow(ignoreBackoff: true)
                }
                hasSeenInitialPath = true
                wasSatisfied = isSatisfied
            }
        }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    func seedInitialProfile(userID: String, displayName: String?) async {
        setActiveUserID(userID)
        let syncEngine = await resolveEngine()
        try? await syncEngine.seedInitialProfileIfNeeded(userID: userID, displayName: displayName)
    }

    func handleVaultCreated(userID: String) async {
        setActiveUserID(userID)
        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.enqueueInitialEncryptedMigration(userID: userID)
        } catch {
            Self.logger.error("Initial E2EE migration enqueue failed: \(error.localizedDescription, privacy: .private)")
        }
        await syncNow(ignoreBackoff: true)
    }

    func handleVaultUnlocked(userID: String) async {
        setActiveUserID(userID)
        await syncNow(ignoreBackoff: true)
    }

    @discardableResult
    func addBook(
        _ mutation: AddBookMutation,
        coverURLString: String?,
        coverUpload: BookCoverUploadMutation?
    ) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.addBookLocally(
                mutation,
                coverURLString: coverURLString,
                coverUpload: coverUpload
            )
        }
    }

    func updateBook(_ mutation: UpdateBookMutation) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.updateBookLocally(mutation)
        }
    }

    func deleteBook(bookID: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteBookLocally(bookID: bookID)
        }
    }

    @discardableResult
    func createTextNote(_ mutation: CreateTextNoteMutation) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.createTextNoteLocally(mutation)
        }
    }

    @discardableResult
    func createVoiceNote(
        _ mutation: VoiceNoteUploadMutation,
        isTranscribing: Bool = false
    ) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.createVoiceNoteLocally(mutation, isTranscribing: isTranscribing)
        }
    }

    func markVoiceTranscriptionProcessing(noteID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.markVoiceTranscriptionProcessingLocally(noteID: noteID)
    }

    func markVoiceTranscriptionFailed(noteID: String, message: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.markVoiceTranscriptionFailedLocally(noteID: noteID, message: message)
        }
    }

    func updateNote(noteID: String, content: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.updateNoteLocally(noteID: noteID, content: content)
        }
    }

    func deleteNote(noteID: String) async throws(APIError) {
        cancelNoteSummary(noteID: noteID)
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteNoteLocally(noteID: noteID)
        }
    }

    @discardableResult
    func createBookAction(_ mutation: CreateBookActionMutation) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.createBookActionLocally(mutation)
        }
    }

    func updateAction(_ mutation: UpdateActionMutation) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.updateActionLocally(mutation)
        }
    }

    func deleteAction(actionID: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteActionLocally(actionID: actionID)
        }
    }

    @discardableResult
    func createQuote(_ mutation: CreateQuoteMutation) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.createQuoteLocally(mutation)
        }
    }

    func updateQuote(_ mutation: UpdateQuoteMutation) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.updateQuoteLocally(mutation)
        }
    }

    func deleteQuote(quoteID: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteQuoteLocally(quoteID: quoteID)
        }
    }

    func updateProfile(
        _ mutation: UpdateMeMutation,
        userID: String? = nil,
        fallbackProfile: ReaderProfile? = nil
    ) async throws(APIError) {
        let resolvedUserID = userID ?? fallbackProfile?.id ?? activeUserID.withLock { $0 }
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.updateProfileLocally(
                mutation,
                userID: resolvedUserID,
                fallbackProfile: fallbackProfile
            )
        }
    }

    @discardableResult
    func uploadAvatar(
        userID: String,
        jpegData: Data,
        fallbackProfile: ReaderProfile? = nil
    ) async throws(APIError) -> URL {
        let coverStore = coverFileStore
        let fileURL: URL
        do {
            fileURL = try await Task.detached(priority: .userInitiated) {
                try coverStore.saveAvatar(userID: userID, jpegData: jpegData)
            }.value
        } catch {
            throw .localStorageFailed("Could not save avatar photo locally.")
        }

        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.enqueueAvatarUploadLocally(
                userID: userID,
                localFilePath: fileURL.path,
                fallbackProfile: fallbackProfile
            )
        }
        return fileURL
    }

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        let syncEngine = await resolveEngine()
        let generation = await syncEngine.currentGeneration()
        let result = try await runAPICall { () async throws(APIError) in
            try await self.apiClient.syncBilling()
        }
        try await syncEngine.applyBillingSync(result, expectedGeneration: generation)
        return result
    }

    func deleteAccount() async throws(APIError) {
        stopMonitoring()
        do {
            try await apiClient.deleteMe()
        } catch {
            startMonitoring()
            throw error
        }
    }

    func applyAccountMetadata(_ profile: ReaderProfile) async {
        let syncEngine = await resolveEngine()
        try? await syncEngine.applyAccountMetadata(profile)
    }

    func syncNow(ignoreBackoff: Bool = false) async {
        guard hasActiveUser else { return }
        let startSessionGeneration = sessionGeneration
        let syncEngine = await resolveEngine()
        guard hasActiveUser, sessionGeneration == startSessionGeneration, !Task.isCancelled else { return }

        do {
            let generation = await syncEngine.currentGeneration()
            let report = try await syncEngine.syncNow(ignoreBackoff: ignoreBackoff)
            guard hasActiveUser, sessionGeneration == startSessionGeneration, !Task.isCancelled else { return }

            isSyncPausedForPro = report.pausedBecauseProRequired
            if let syncedProfile = report.syncedProfile {
                onProfileSynced?(syncedProfile)
            } else if report.skippedBecauseVaultLocked {
                let profile = try await apiClient.getMe()
                guard hasActiveUser, sessionGeneration == startSessionGeneration, !Task.isCancelled else { return }
                try await syncEngine.applyAccountMetadata(profile, expectedGeneration: generation)
                onProfileSynced?(profile)
            }
        } catch .cancelled {
            return
        } catch .unauthenticated {
            guard hasActiveUser, sessionGeneration == startSessionGeneration else { return }
            await handleUnauthenticatedError()
        } catch {
            Self.logger.error("Sync failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    func wipeLocalData() async {
        stopMonitoring()
        setActiveUserID(nil)

        let pendingDownloads = Array(inFlightBlobDownloads.values)
        inFlightBlobDownloads.removeAll()
        for task in pendingDownloads {
            task.cancel()
        }
        for task in pendingDownloads {
            _ = try? await task.value
        }

        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.wipeAllLocalData()
            isSyncPausedForPro = false
        } catch {
            Self.logger.error("Local store wipe failed: \(error.localizedDescription, privacy: .private)")
        }
        await coverFileStore.wipeAllStoredCovers()
        voiceAudioFileStore.wipeAllStoredAudio()
        DataExportFileWriter.wipeAllTemporaryExports()
    }

    func performLocalMutation<T>(
        _ operation: (SyncEngine) async throws(APIError) -> T
    ) async throws(APIError) -> T {
        let syncEngine = await resolveEngine()
        let result = try await operation(syncEngine)
        triggerBackgroundSync()
        return result
    }

    func runAPICall<T>(
        _ operation: () async throws(APIError) -> T
    ) async throws(APIError) -> T {
        let startSessionGeneration = sessionGeneration
        do {
            return try await operation()
        } catch .unauthenticated {
            if sessionGeneration == startSessionGeneration {
                await handleUnauthenticatedError()
            }
            throw .unauthenticated
        }
    }

    nonisolated func resolveVaultCredentials() -> VaultSyncCredentials? {
        guard let userID = activeUserID.withLock({ $0 }),
            !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let stored = try? vaultKeyStore?.loadKey(for: userID)
        else {
            return nil
        }
        return VaultSyncCredentials(userID: userID, masterKey: stored.masterKeyData)
    }

    func handleUnauthenticatedError() async {
        if let onUnauthenticated {
            await onUnauthenticated()
        } else {
            await wipeLocalData()
        }
    }

    func triggerBackgroundSync() {
        guard hasActiveUser else { return }
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.backgroundSyncTasks.removeValue(forKey: taskID) }
            await self.syncNow(ignoreBackoff: true)
        }
        backgroundSyncTasks[taskID] = task
    }

    func resolveEngine() async -> SyncEngine {
        if let engineTask {
            return await engineTask.value
        }
        let container = modelContainer
        let api = apiClient
        let media = mediaClient
        let credentialsProvider: @Sendable () async -> VaultSyncCredentials? = { [weak self] in
            self?.resolveVaultCredentials()
        }
        let task = Task<SyncEngine, Never> {
            await SyncEngine.create(
                modelContainer: container,
                apiClient: api,
                mediaClient: media,
                vaultCredentialsProvider: credentialsProvider
            )
        }
        engineTask = task
        return await task.value
    }

    func beginNoteSummary(noteID: String) -> UInt64 {
        inFlightNoteSummaries.removeValue(forKey: noteID)?.cancel()
        summarizingNoteIDs.remove(noteID)
        nextNoteSummaryToken += 1
        let token = nextNoteSummaryToken
        noteSummaryTokens[noteID] = token
        summarizingNoteIDs.insert(noteID)
        return token
    }

    func finishNoteSummary(noteID: String, token: UInt64) {
        guard noteSummaryTokens[noteID] == token else { return }
        summarizingNoteIDs.remove(noteID)
        inFlightNoteSummaries.removeValue(forKey: noteID)
        noteSummaryTokens.removeValue(forKey: noteID)
    }

    func cancelNoteSummary(noteID: String) {
        inFlightNoteSummaries.removeValue(forKey: noteID)?.cancel()
        noteSummaryTokens.removeValue(forKey: noteID)
        summarizingNoteIDs.remove(noteID)
    }

    private func cancelAllBackgroundSyncs() {
        for task in backgroundSyncTasks.values {
            task.cancel()
        }
        backgroundSyncTasks.removeAll()
    }

    private func cancelAllNoteSummaries() {
        for task in inFlightNoteSummaries.values {
            task.cancel()
        }
        inFlightNoteSummaries.removeAll()
        noteSummaryTokens.removeAll()
        summarizingNoteIDs.removeAll()
    }
}
