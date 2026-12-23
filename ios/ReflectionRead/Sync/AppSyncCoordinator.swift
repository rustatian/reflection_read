import Foundation
import Network
import Observation
import OSLog
import ReflectionReadCore
import SwiftData

@MainActor
@Observable
final class AppSyncCoordinator {
    static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "AppSyncCoordinator"
    )

    private(set) var isLibrarySyncPaused = false
    private(set) var isSyncPausedForPro = false
    private(set) var summarizingNoteIDs: Set<String> = []
    var onUnauthenticated: (@MainActor () async -> Void)?
    var onProfileSynced: (@MainActor (ReaderProfile) -> Void)?
    var isVaultUnlocked: @MainActor () -> Bool = { true }

    let modelContainer: ModelContainer
    let apiClient: any APIClientProtocol
    let aiClient: (any AiAPIClientProtocol)?
    let mediaClient: any MediaTransferClientProtocol
    let speechTranscriber: any OnDeviceSpeechTranscribing
    let coverFileStore: BookCoverFileStore
    let voiceAudioFileStore: VoiceAudioFileStore
    private let dismissedReflectQuestionStore: DismissedReflectQuestionStore
    private let dictationDirectory: URL

    private let vaultKeyStore: (any VaultKeyStore)?
    private let syncPreferences: UserDefaults
    private var activeUserID: String?
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var pendingPauseCleanup: Task<Void, Never>?
    private var pauseCleanupToken: UInt64 = 0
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
        syncPreferences: UserDefaults = .standard,
        speechTranscriber: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared,
        coverFileStore: BookCoverFileStore = .shared,
        voiceAudioFileStore: VoiceAudioFileStore = .shared,
        dictationDirectory: URL = VoiceDictationController.temporaryDirectoryURL
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.aiClient = aiClient ?? (apiClient as? any AiAPIClientProtocol)
        self.mediaClient = mediaClient
        self.vaultKeyStore = vaultKeyStore
        self.syncPreferences = syncPreferences
        self.speechTranscriber = speechTranscriber
        self.coverFileStore = coverFileStore
        self.voiceAudioFileStore = voiceAudioFileStore
        self.dictationDirectory = dictationDirectory
        self.dismissedReflectQuestionStore = DismissedReflectQuestionStore(userDefaults: syncPreferences)
        if let initialUserID { setActiveUserID(initialUserID) }
    }

    var hasActiveUser: Bool {
        guard let activeUserID else { return false }
        return !activeUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func setActiveUserID(_ userID: String?) {
        guard activeUserID != userID || userID == nil else { return }
        sessionGeneration &+= 1
        cancelAllBackgroundSyncs()
        cancelAllNoteSummaries()
        activeUserID = userID
        isLibrarySyncPaused = userID.map { syncPreferences.bool(forKey: pauseKey($0)) } ?? false
        isSyncPausedForPro = false
    }

    private func pauseKey(_ userID: String) -> String {
        "librarySyncPaused.\(userID)"
    }

    func setLibrarySyncPaused(_ paused: Bool, userID: String) async {
        guard activeUserID == userID else { return }
        updateLibrarySyncPaused(paused, userID: userID)
        await waitForPauseCleanup()
    }

    func updateLibrarySyncPaused(_ paused: Bool, userID: String) {
        guard activeUserID == userID, isLibrarySyncPaused != paused else { return }
        isLibrarySyncPaused = paused
        syncPreferences.set(paused, forKey: pauseKey(userID))
        guard paused else { return }

        if isSyncPausedForPro { isSyncPausedForPro = false }
        cancelAllBackgroundSyncs()
        let downloads = Array(inFlightBlobDownloads.values)
        for task in downloads { task.cancel() }
        let previousCleanup = pendingPauseCleanup
        pauseCleanupToken &+= 1
        let token = pauseCleanupToken
        pendingPauseCleanup = Task { [weak self] in
            if let previousCleanup {
                await previousCleanup.value
            }
            guard let self else { return }
            if let engineTask = self.engineTask {
                await engineTask.value.cancelLibrarySync()
            }
            for task in downloads {
                _ = try? await task.value
            }
            if self.pauseCleanupToken == token {
                self.pendingPauseCleanup = nil
            }
        }
    }

    func waitForPauseCleanup() async {
        while let cleanup = pendingPauseCleanup {
            await cleanup.value
            guard !Task.isCancelled else { return }
        }
    }

    func loadLocalProfile(_ userID: String) async -> ReaderProfile? {
        try? await resolveEngine().localProfile(for: userID)
    }

    func prepareLocalStore(_ userID: String, allowLegacyOwnership: Bool = false) async throws(AuthError) {
        do {
            try await resolveEngine().prepareLocalStore(
                for: userID,
                allowLegacyOwnership: allowLegacyOwnership
            )
        } catch let error as AuthError {
            throw error
        } catch {
            throw .invalidRequest("Could not open the saved library. Try again.")
        }
    }

    func startMonitoring() {
        guard monitorTask == nil else { return }

        monitorTask = Task { [weak self] in
            var hasSeenInitialPath = false
            var wasSatisfied = false
            for await path in NWPathMonitor() {
                guard let self, !Task.isCancelled else { break }
                let isSatisfied = path.status == .satisfied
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
        let syncEngine = await resolveEngine()
        try? await syncEngine.seedInitialProfileIfNeeded(userID: userID, displayName: displayName)
    }

    func prepareInitialSync(userID: String) async -> Bool {
        guard activeUserID == userID else { return false }
        let session = sessionGeneration
        let syncEngine = await resolveEngine()
        guard session == sessionGeneration, !Task.isCancelled else { return false }
        do {
            try await syncEngine.enqueueInitialEncryptedMigration(userID: userID)
            return session == sessionGeneration
        } catch {
            Self.logger.error("Initial E2EE migration enqueue failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    func handleVaultCreated(userID: String) async {
        await setLibrarySyncPaused(false, userID: userID)
        handleVaultUnlocked(userID: userID)
    }

    func handleVaultUnlocked(userID: String) {
        guard activeUserID == userID else { return }
        triggerBackgroundSync()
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
        dismissedReflectQuestionStore.clear(bookID: bookID)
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
    func saveReflectAnswer(_ mutation: SaveReflectAnswerMutation) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.saveReflectAnswerLocally(mutation)
        }
    }

    func deleteReflectAnswer(answerID: String) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteReflectAnswerLocally(answerID: answerID)
        }
    }

    func recordDismissedReflectQuestion(
        _ question: String,
        for userBookID: String,
        expectedSessionGeneration: UInt64? = nil
    ) {
        guard hasActiveUser else { return }
        if let expectedSessionGeneration, sessionGeneration != expectedSessionGeneration {
            return
        }
        dismissedReflectQuestionStore.record(question, for: userBookID)
    }

    func dismissedReflectQuestions(for userBookID: String) -> [String] {
        dismissedReflectQuestionStore.questions(for: userBookID)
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

    @discardableResult
    func renameAskBookNotesThread(
        userBookID: String,
        threadID: String?,
        title: String
    ) async throws(APIError) -> String {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.renameAskBookNotesThreadLocally(
                userBookID: userBookID,
                threadID: threadID,
                title: title
            )
        }
    }

    func deleteAskBookNotesThread(userBookID: String, threadID: String?) async throws(APIError) {
        try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.deleteAskBookNotesThreadLocally(
                userBookID: userBookID,
                threadID: threadID
            )
        }
    }

    func updateProfile(
        _ mutation: UpdateMeMutation,
        userID: String? = nil,
        fallbackProfile: ReaderProfile? = nil
    ) async throws(APIError) {
        let resolvedUserID = userID ?? fallbackProfile?.id ?? activeUserID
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
            if let activeUserID { syncPreferences.removeObject(forKey: pauseKey(activeUserID)) }
        } catch {
            startMonitoring()
            throw error
        }
    }

    func applyAccountMetadata(_ profile: ReaderProfile) async {
        let syncEngine = await resolveEngine()
        _ = try? await syncEngine.applyAccountMetadata(profile)
    }

    func syncNow(
        ignoreBackoff: Bool = false,
        freshProfile: ReaderProfile? = nil,
        refreshAccountIfPaused: Bool = false,
        checkVault: @MainActor () async -> Void = {}
    ) async {
        guard hasActiveUser else { return }
        let startSessionGeneration = sessionGeneration
        func isCurrentSession() -> Bool {
            sessionGeneration == startSessionGeneration && !Task.isCancelled
        }
        let syncEngine = await resolveEngine()
        guard isCurrentSession() else { return }

        do {
            let generation = await syncEngine.currentGeneration()
            if let freshProfile {
                guard activeUserID == freshProfile.id else { return }
                try await syncEngine.applyAccountMetadata(freshProfile, expectedGeneration: generation)
                guard isCurrentSession() else { return }
                // Show the current subscription while waiting for the vault and any new Keychain item.
                await checkVault()
            }
            guard isCurrentSession() else { return }
            if !isLibrarySyncPaused {
                await waitForPauseCleanup()
                guard isCurrentSession() else { return }
            }
            if isLibrarySyncPaused {
                guard refreshAccountIfPaused else { return }
            } else {
                let report = try await syncEngine.syncNow(ignoreBackoff: ignoreBackoff)
                guard !isLibrarySyncPaused, isCurrentSession() else { return }
                if isSyncPausedForPro != report.pausedBecauseProRequired {
                    isSyncPausedForPro = report.pausedBecauseProRequired
                }
                if let syncedProfile = report.syncedProfile {
                    onProfileSynced?(syncedProfile)
                    return
                }
                guard report.skippedBecauseVaultLocked else { return }
            }
            guard freshProfile == nil else { return }
            let profile = try await apiClient.getMe()
            guard activeUserID == profile.id, isCurrentSession() else { return }
            guard try await syncEngine.applyAccountMetadata(profile, expectedGeneration: generation) else { return }
            guard isCurrentSession() else { return }
            onProfileSynced?(profile)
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
        VoiceDictationController.wipeAllTemporaryDictationFiles(in: dictationDirectory)
        DataExportFileWriter.wipeAllTemporaryExports()
        dismissedReflectQuestionStore.clearAll()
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

    func resolveVaultCredentials() async -> VaultSyncCredentials? {
        guard !isLibrarySyncPaused, hasActiveUser, isVaultUnlocked(), let userID = activeUserID, let vaultKeyStore
        else {
            return nil
        }
        let generation = sessionGeneration
        let key = await Self.readStoredKey(from: vaultKeyStore, userID: userID)
        guard let stored = key, generation == sessionGeneration, !isLibrarySyncPaused, isVaultUnlocked(),
            !Task.isCancelled
        else {
            return nil
        }
        return VaultSyncCredentials(userID: userID, masterKey: stored.masterKeyData)
    }

    @concurrent
    private static func readStoredKey(from store: any VaultKeyStore, userID: String) async -> VaultStoredKey? {
        try? store.loadKey(for: userID)
    }

    func handleUnauthenticatedError() async {
        if let onUnauthenticated {
            await onUnauthenticated()
        } else {
            await wipeLocalData()
        }
    }

    func triggerBackgroundSync() {
        guard hasActiveUser, !isLibrarySyncPaused else { return }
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
            await self?.resolveVaultCredentials()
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
