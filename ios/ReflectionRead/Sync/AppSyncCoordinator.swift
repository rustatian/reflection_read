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
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "AppSyncCoordinator"
    )

    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var pendingOutboxCount = 0
    private(set) var isSyncPausedForPro = false
    private(set) var summarizingNoteIDs: Set<String> = []
    var onUnauthenticated: (@MainActor () async -> Void)?
    var onProfileSynced: (@MainActor (ReaderProfile) -> Void)?

    private let modelContainer: ModelContainer
    private let apiClient: any APIClientProtocol
    private let aiClient: (any AiAPIClientProtocol)?
    private let mediaClient: any MediaTransferClientProtocol
    private let vaultKeyStore: (any VaultKeyStore)?
    private let speechTranscriber: any OnDeviceSpeechTranscribing
    private let coverFileStore: BookCoverFileStore
    private let voiceAudioFileStore: VoiceAudioFileStore
    private let activeUserID = Mutex<String?>(nil)
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var inFlightBlobDownloads: [String: Task<URL, Error>] = [:]
    private var inFlightNoteSummaries: [String: Task<Void, Never>] = [:]
    private var noteSummaryTokens: [String: UInt64] = [:]
    private var nextNoteSummaryToken: UInt64 = 0
    private var activeSyncCount = 0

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

    func setActiveUserID(_ userID: String?) {
        activeUserID.withLock { $0 = userID }
        if userID == nil {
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
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
    }

    func handleVaultCreated(userID: String) async {
        setActiveUserID(userID)
        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.enqueueInitialEncryptedMigration(userID: userID)
            if let count = try? await syncEngine.pendingOutboxCount() {
                pendingOutboxCount = count
            }
        } catch {
            Self.logger.error("Initial E2EE migration enqueue failed: \(error.localizedDescription, privacy: .private)")
        }
        await syncNow(ignoreBackoff: true)
    }

    func handleVaultUnlocked(userID: String) async {
        setActiveUserID(userID)
        await syncNow(ignoreBackoff: true)
    }

    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        do {
            return try await apiClient.searchBooks(query: query, isbn: isbn, limit: limit)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }
    }

    func suggestSkills(
        title: String,
        author: String,
        subjects: [String]
    ) async throws(APIError) -> [String] {
        guard let aiClient else {
            return []
        }
        do {
            return try await aiClient.suggestBookSkills(
                title: title,
                author: author,
                subjects: subjects
            )
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }
    }

    func transcribeVoiceNote(
        audioURL: URL,
        durationSeconds: Int,
        bookTitle: String,
        bookAuthor: String,
        preferOnDevice: Bool,
        allowCloudAI: Bool
    ) async -> VoiceTranscriptionOutcome {
        let router = VoiceTranscriptionRouter(
            onDeviceSpeech: speechTranscriber,
            cloudAI: aiClient
        )
        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: durationSeconds,
            bookTitle: bookTitle,
            bookAuthor: bookAuthor,
            preferOnDevice: preferOnDevice,
            allowCloudAI: allowCloudAI
        )
        if case .failed(.unauthenticated) = outcome {
            await handleUnauthenticatedError()
        }
        return outcome
    }

    @discardableResult
    func addBook(
        _ mutation: AddBookMutation,
        coverURLString: String?,
        coverUpload: BookCoverUploadMutation?
    ) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let bookID = try await syncEngine.addBookLocally(
            mutation,
            coverURLString: coverURLString,
            coverUpload: coverUpload
        )
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return bookID
    }

    func updateBook(_ mutation: UpdateBookMutation) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.updateBookLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func deleteBook(bookID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.deleteBookLocally(bookID: bookID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    @discardableResult
    func createTextNote(_ mutation: CreateTextNoteMutation) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let noteID = try await syncEngine.createTextNoteLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return noteID
    }

    @discardableResult
    func createVoiceNote(
        _ mutation: VoiceNoteUploadMutation,
        isTranscribing: Bool = false
    ) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let noteID = try await syncEngine.createVoiceNoteLocally(mutation, isTranscribing: isTranscribing)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return noteID
    }

    func markVoiceTranscriptionProcessing(noteID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.markVoiceTranscriptionProcessingLocally(noteID: noteID)
    }

    func markVoiceTranscriptionFailed(noteID: String, message: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.markVoiceTranscriptionFailedLocally(noteID: noteID, message: message)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func updateNote(noteID: String, content: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.updateNoteLocally(noteID: noteID, content: content)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func deleteNote(noteID: String) async throws(APIError) {
        inFlightNoteSummaries.removeValue(forKey: noteID)?.cancel()
        noteSummaryTokens.removeValue(forKey: noteID)
        summarizingNoteIDs.remove(noteID)
        let syncEngine = await resolveEngine()
        try await syncEngine.deleteNoteLocally(noteID: noteID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    @discardableResult
    func scheduleNoteSummary(
        noteID: String,
        content: String,
        bookTitle: String,
        bookAuthor: String,
        onError: (@MainActor @Sendable (APIError) -> Void)? = nil
    ) -> Task<Void, Never> {
        inFlightNoteSummaries.removeValue(forKey: noteID)?.cancel()
        summarizingNoteIDs.remove(noteID)

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            noteSummaryTokens.removeValue(forKey: noteID)
            return Task {}
        }
        guard let aiClient else {
            noteSummaryTokens.removeValue(forKey: noteID)
            onError?(.unavailable("AI summary service is not available."))
            return Task {}
        }

        nextNoteSummaryToken += 1
        let token = nextNoteSummaryToken
        noteSummaryTokens[noteID] = token
        summarizingNoteIDs.insert(noteID)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.noteSummaryTokens[noteID] == token {
                    self.summarizingNoteIDs.remove(noteID)
                    self.inFlightNoteSummaries.removeValue(forKey: noteID)
                    self.noteSummaryTokens.removeValue(forKey: noteID)
                }
            }

            let summary: String
            do throws(APIError) {
                summary = try await aiClient.summarizeNote(
                    SummarizeNoteInput(
                        content: trimmed,
                        bookTitle: bookTitle,
                        bookAuthor: bookAuthor
                    )
                )
            } catch .unauthenticated {
                await self.handleUnauthenticatedError()
                return
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                Self.logger.info("Note summary skipped: \(error.localizedDescription, privacy: .private)")
                if self.noteSummaryTokens[noteID] == token {
                    onError?(error)
                }
                return
            }

            guard !Task.isCancelled, self.noteSummaryTokens[noteID] == token else {
                return
            }

            let syncEngine = await self.resolveEngine()
            do {
                try await syncEngine.saveNoteSummaryLocally(
                    noteID: noteID,
                    summary: summary,
                    expectedContent: content
                )
                if let count = try? await syncEngine.pendingOutboxCount() {
                    self.pendingOutboxCount = count
                }
                self.triggerBackgroundSync()
            } catch {
                Self.logger.error("Failed to store note AI summary locally: \(error.localizedDescription, privacy: .private)")
            }
        }
        inFlightNoteSummaries[noteID] = task
        return task
    }

    func downloadVoiceNoteAudio(noteID: String) async throws(APIError) -> URL {
        let context = modelContainer.mainContext
        let targetNoteID = noteID
        let note: LocalNote?
        do {
            let descriptor = FetchDescriptor<LocalNote>(
                predicate: #Predicate { $0.id == targetNoteID && $0.deletedAt == nil }
            )
            note = try context.fetch(descriptor).first
        } catch {
            throw .localStorageFailed("Could not look up voice note metadata.")
        }

        guard let note, let blobID = note.audioBlobID, !blobID.isEmpty else {
            throw .notFound("Voice recording is not available.")
        }

        let destinationURL: URL
        do {
            let audioStore = self.voiceAudioFileStore
            destinationURL = try await Task.detached(priority: .userInitiated) {
                try audioStore.audioFileURL(noteID: noteID)
            }.value
        } catch {
            throw .localStorageFailed("Could not prepare local audio cache.")
        }

        try await downloadAndDecryptBlob(
            blobID: blobID,
            destinationURL: destinationURL,
            applyProtection: { [voiceAudioFileStore] url in
                try? voiceAudioFileStore.applyProtection(to: url)
            }
        )

        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.setNoteLocalAudioPath(noteID: noteID, localAudioPath: destinationURL.path)
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            throw error
        }
        return destinationURL
    }

    func downloadCustomCover(bookID: String, blobID: String) async throws(APIError) -> URL {
        let destinationURL: URL
        do {
            let coverStore = self.coverFileStore
            destinationURL = try await Task.detached(priority: .userInitiated) {
                try coverStore.customCoverFileURL(bookID: bookID)
            }.value
        } catch {
            throw .localStorageFailed("Could not prepare local cover cache.")
        }

        try await downloadAndDecryptBlob(
            blobID: blobID,
            destinationURL: destinationURL,
            invalidateCoverCache: true,
            applyProtection: { [coverFileStore] url in
                try? coverFileStore.applyProtection(to: url)
            }
        )

        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.setBookCustomCoverLocalPath(bookID: bookID, localPath: destinationURL.path)
        } catch {
            let coverStore = self.coverFileStore
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: destinationURL)
                coverStore.invalidateCache(forLocalPath: destinationURL.path)
            }
            throw error
        }
        return destinationURL
    }

    func downloadAvatar(userID: String, blobID: String) async throws(APIError) -> URL {
        let destinationURL: URL
        do {
            let coverStore = self.coverFileStore
            destinationURL = try await Task.detached(priority: .userInitiated) {
                try coverStore.avatarFileURL(userID: userID)
            }.value
        } catch {
            throw .localStorageFailed("Could not prepare local avatar cache.")
        }

        try await downloadAndDecryptBlob(
            blobID: blobID,
            destinationURL: destinationURL,
            invalidateCoverCache: true,
            applyProtection: { [coverFileStore] url in
                try? coverFileStore.applyProtection(to: url)
            }
        )

        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.setProfileAvatarLocalPath(userID: userID, localPath: destinationURL.path)
        } catch {
            let coverStore = self.coverFileStore
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: destinationURL)
                coverStore.invalidateCache(forLocalPath: destinationURL.path)
            }
            throw error
        }
        return destinationURL
    }

    @discardableResult
    func generateBookReflection(userBookID: String) async throws(APIError) -> String {
        guard let aiClient else {
            throw .unavailable("AI reflection service is not available.")
        }

        let input = try buildReflectionInput(userBookID: userBookID)
        let result: StatelessReflectionResult
        do {
            result = try await aiClient.generateReflection(input)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let syncEngine = await resolveEngine()
        let reflectionID = try await syncEngine.saveGeneratedReflectionLocally(
            userBookID: userBookID,
            result: result
        )
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return reflectionID
    }

    func askBookNotes(
        userBookID: String,
        question: String,
        history: [StatelessChatTurnInput] = []
    ) async throws(APIError) -> AskBookNotesResult {
        guard let aiClient else {
            throw .unavailable("Ask My Notes service is not available.")
        }

        let input = try buildAskBookNotesInput(
            userBookID: userBookID,
            question: question,
            history: history
        )
        do {
            return try await aiClient.askBookNotes(input)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }
    }

    @discardableResult
    func createBookAction(_ mutation: CreateBookActionMutation) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let actionID = try await syncEngine.createBookActionLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return actionID
    }

    func updateAction(_ mutation: UpdateActionMutation) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.updateActionLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func deleteAction(actionID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.deleteActionLocally(actionID: actionID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    @discardableResult
    func createQuote(_ mutation: CreateQuoteMutation) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let quoteID = try await syncEngine.createQuoteLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return quoteID
    }

    func updateQuote(_ mutation: UpdateQuoteMutation) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.updateQuoteLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func deleteQuote(quoteID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.deleteQuoteLocally(quoteID: quoteID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    @discardableResult
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> String {
        guard let aiClient else {
            throw .unavailable("AI insights service is not available.")
        }

        let input = try buildInsightInput(period: period)
        let keyInsight: String
        do {
            keyInsight = try await aiClient.generateInsight(input)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let syncEngine = await resolveEngine()
        _ = try await syncEngine.saveGeneratedInsightLocally(period: period, keyInsight: keyInsight)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return keyInsight
    }

    func updateProfile(
        _ mutation: UpdateMeMutation,
        userID: String? = nil,
        fallbackProfile: ReaderProfile? = nil
    ) async throws(APIError) {
        let syncEngine = await resolveEngine()
        let resolvedUserID = userID ?? fallbackProfile?.id ?? activeUserID.withLock { $0 }
        try await syncEngine.updateProfileLocally(
            mutation,
            userID: resolvedUserID,
            fallbackProfile: fallbackProfile
        )
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    @discardableResult
    func uploadAvatar(
        userID: String,
        jpegData: Data,
        fallbackProfile: ReaderProfile? = nil
    ) async throws(APIError) -> URL {
        let fileURL: URL
        do {
            fileURL = try coverFileStore.saveAvatar(userID: userID, jpegData: jpegData)
        } catch {
            throw .localStorageFailed("Could not save avatar photo locally.")
        }

        let syncEngine = await resolveEngine()
        try await syncEngine.enqueueAvatarUploadLocally(
            userID: userID,
            localFilePath: fileURL.path,
            fallbackProfile: fallbackProfile
        )
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return fileURL
    }

    func syncBilling() async throws(APIError) -> BillingSyncResult {
        let syncEngine = await resolveEngine()
        let generation = await syncEngine.currentGeneration()
        let result: BillingSyncResult
        do {
            result = try await apiClient.syncBilling()
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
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
        let syncEngine = await resolveEngine()
        activeSyncCount += 1
        isSyncing = true
        defer {
            activeSyncCount -= 1
            isSyncing = activeSyncCount > 0
        }

        do {
            let generation = await syncEngine.currentGeneration()
            let report = try await syncEngine.syncNow(ignoreBackoff: ignoreBackoff)
            pendingOutboxCount = report.pendingOutboxCount
            isSyncPausedForPro = report.pausedBecauseProRequired
            if !report.skippedBecauseVaultLocked {
                lastSyncedAt = Date()
            }
            if let syncedProfile = report.syncedProfile {
                onProfileSynced?(syncedProfile)
            } else if report.skippedBecauseVaultLocked {
                let profile = try await apiClient.getMe()
                try await syncEngine.applyAccountMetadata(profile, expectedGeneration: generation)
                onProfileSynced?(profile)
            }
        } catch .cancelled {
            return
        } catch .unauthenticated {
            await handleUnauthenticatedError()
        } catch {
            Self.logger.error("Sync failed: \(error.localizedDescription, privacy: .private)")
            if let count = try? await syncEngine.pendingOutboxCount() {
                pendingOutboxCount = count
            }
        }
    }

    func wipeLocalData() async {
        stopMonitoring()
        setActiveUserID(nil)
        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.wipeAllLocalData()
            pendingOutboxCount = 0
            isSyncPausedForPro = false
            lastSyncedAt = nil
        } catch {
            Self.logger.error("Local store wipe failed: \(error.localizedDescription, privacy: .private)")
        }
        for task in inFlightBlobDownloads.values {
            task.cancel()
        }
        inFlightBlobDownloads.removeAll()
        coverFileStore.wipeAllStoredCovers()
        voiceAudioFileStore.wipeAllStoredAudio()
        DataExportFileWriter.wipeAllTemporaryExports()
    }

    private func downloadAndDecryptBlob(
        blobID: String,
        destinationURL: URL,
        invalidateCoverCache: Bool = false,
        applyProtection: @escaping @Sendable (URL) -> Void
    ) async throws(APIError) {
        let downloadKey = "\(blobID):\(destinationURL.path)"
        if let existingTask = inFlightBlobDownloads[downloadKey] {
            do {
                _ = try await existingTask.value
                return
            } catch let apiError as APIError {
                throw apiError
            } catch is CancellationError {
                throw .cancelled
            } catch {
                throw .unavailable("Could not download synced media.")
            }
        }

        let task = Task<URL, Error> { @MainActor in
            defer { self.inFlightBlobDownloads.removeValue(forKey: downloadKey) }
            try await self.performDownloadAndDecryptBlob(
                blobID: blobID,
                destinationURL: destinationURL,
                invalidateCoverCache: invalidateCoverCache,
                applyProtection: applyProtection
            )
            return destinationURL
        }
        inFlightBlobDownloads[downloadKey] = task

        do {
            _ = try await task.value
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Could not download synced media.")
        }
    }

    private func performDownloadAndDecryptBlob(
        blobID: String,
        destinationURL: URL,
        invalidateCoverCache: Bool = false,
        applyProtection: @escaping @Sendable (URL) -> Void
    ) async throws(APIError) {
        guard let credentials = resolveVaultCredentials() else {
            throw .failedPrecondition("Unlock your encryption vault on this device to view synced media.")
        }

        let signedDownload: SignedBlobDownloadURL
        do {
            signedDownload = try await apiClient.getBlobDownloadURL(blobID: blobID)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let tempEncURL = FileManager.default.temporaryDirectory
            .appending(path: "enc-download-\(blobID)-\(UUIDv7.generate()).enc")

        do {
            try await mediaClient.downloadFile(from: signedDownload.downloadURL, to: tempEncURL)
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: tempEncURL)
            }
            throw error
        }

        try await Self.decryptAndInstallBlob(
            from: tempEncURL,
            to: destinationURL,
            credentials: credentials,
            blobID: blobID,
            applyProtection: applyProtection,
            coverFileStore: invalidateCoverCache ? self.coverFileStore : nil
        )
    }

    private nonisolated static func decryptAndInstallBlob(
        from tempEncURL: URL,
        to destinationURL: URL,
        credentials: VaultSyncCredentials,
        blobID: String,
        applyProtection: @escaping @Sendable (URL) -> Void,
        coverFileStore: BookCoverFileStore?
    ) async throws(APIError) {
        let task = Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: tempEncURL) }

            try Task.checkCancellation()
            let fileManager = FileManager.default
            let destinationDir = destinationURL.deletingLastPathComponent()
            do {
                try fileManager.createDirectory(
                    at: destinationDir,
                    withIntermediateDirectories: true
                )
            } catch {
                throw APIError.localStorageFailed("Could not create local cache directory.")
            }

            let stagingURL = destinationDir.appending(path: ".staging-\(UUIDv7.generate()).tmp")
            defer { try? fileManager.removeItem(at: stagingURL) }

            do {
                try VaultCrypto.decryptBlobFile(
                    from: tempEncURL,
                    to: stagingURL,
                    masterKey: credentials.masterKey,
                    userID: credentials.userID,
                    blobID: blobID
                )
                applyProtection(stagingURL)
            } catch {
                throw APIError.failedPrecondition("Could not decrypt synced media. Verify your Recovery Key.")
            }

            try Task.checkCancellation()
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    _ = try fileManager.replaceItemAt(destinationURL, withItemAt: stagingURL)
                } else {
                    try fileManager.moveItem(at: stagingURL, to: destinationURL)
                }
                coverFileStore?.invalidateCache(forLocalPath: destinationURL.path)
            } catch {
                throw APIError.localStorageFailed("Could not save decrypted media to local cache.")
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .localStorageFailed("Could not save decrypted media to local cache.")
        }
    }

    private func buildReflectionInput(userBookID: String) throws(APIError) -> GenerateReflectionInput {
        let context = modelContainer.mainContext
        let targetBookID = userBookID

        let book: LocalBook
        let notes: [LocalNote]
        let allBooks: [LocalBook]
        let allReflections: [LocalReflection]
        let bookActions: [LocalReflectionAction]
        let localProfile: LocalReaderProfile?
        do {
            guard let foundBook = try context.fetch(
                FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == targetBookID && $0.deletedAt == nil })
            ).first else {
                throw APIError.notFound("Book not found locally.")
            }
            book = foundBook
            notes = try context.fetch(
                FetchDescriptor<LocalNote>(
                    predicate: #Predicate { $0.userBookID == targetBookID && $0.deletedAt == nil },
                    sortBy: [SortDescriptor(\.createdAt, order: .forward)]
                )
            )
            allBooks = try context.fetch(
                FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil })
            )
            allReflections = try context.fetch(
                FetchDescriptor<LocalReflection>(
                    predicate: #Predicate { $0.deletedAt == nil },
                    sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
                )
            )
            bookActions = try context.fetch(
                FetchDescriptor<LocalReflectionAction>(
                    predicate: #Predicate { $0.userBookID == targetBookID && $0.deletedAt == nil },
                    sortBy: [SortDescriptor(\.sortOrder, order: .forward)]
                )
            )
            localProfile = try context.fetch(FetchDescriptor<LocalReaderProfile>()).first
        } catch let apiError as APIError {
            throw apiError
        } catch {
            throw .localStorageFailed("Could not read book notes for reflection.")
        }

        let usableNotes = notes.compactMap { note -> StatelessBookNoteInput? in
            let trimmed = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return StatelessBookNoteInput(kind: note.kind, content: trimmed)
        }
        guard !usableNotes.isEmpty else {
            throw .failedPrecondition("Add at least one note before generating a reflection.")
        }

        let booksByID = Dictionary(uniqueKeysWithValues: allBooks.map { ($0.id, $0) })
        var seenPriorBookIDs: Set<String> = [userBookID]
        var priorReflections: [StatelessPriorReflectionInput] = []
        for reflection in allReflections where reflection.status == .ready {
            guard priorReflections.count < 10 else { break }
            guard let summary = reflection.summaryShort?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !summary.isEmpty,
                  seenPriorBookIDs.insert(reflection.userBookID).inserted,
                  let priorBook = booksByID[reflection.userBookID] else {
                continue
            }
            priorReflections.append(
                StatelessPriorReflectionInput(
                    bookTitle: priorBook.title,
                    bookAuthor: priorBook.author,
                    summaryShort: summary
                )
            )
        }

        let profileInput = StatelessReaderProfileInput(
            displayName: localProfile?.displayName ?? "",
            roleHeadline: localProfile?.roleHeadline ?? "",
            bio: localProfile?.bio ?? "",
            focusSkills: localProfile?.focusSkillNames ?? []
        )

        return GenerateReflectionInput(
            profile: profileInput,
            bookTitle: book.title,
            bookAuthor: book.author,
            bookSkills: book.skillNames,
            notes: usableNotes,
            priorReflections: priorReflections,
            existingActions: bookActions.map(\.text)
        )
    }

    private func buildAskBookNotesInput(
        userBookID: String,
        question: String,
        history: [StatelessChatTurnInput]
    ) throws(APIError) -> AskBookNotesInput {
        let validQuestion: String
        switch AskMyNotesValidation.validateQuestion(question) {
        case let .success(clean):
            validQuestion = clean
        case let .failure(validationError):
            throw .invalidArgument(validationError.localizedDescription)
        }

        let context = modelContainer.mainContext
        let targetBookID = userBookID
        let book: LocalBook
        let notes: [LocalNote]
        do {
            guard let foundBook = try context.fetch(
                FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == targetBookID && $0.deletedAt == nil })
            ).first else {
                throw APIError.notFound("Book not found locally.")
            }
            book = foundBook
            notes = try context.fetch(
                FetchDescriptor<LocalNote>(
                    predicate: #Predicate { $0.userBookID == targetBookID && $0.deletedAt == nil },
                    sortBy: [SortDescriptor(\.createdAt, order: .forward)]
                )
            )
        } catch let apiError as APIError {
            throw apiError
        } catch {
            throw .localStorageFailed("Could not read book notes.")
        }

        let noteInputs = notes.map {
            AskBookNoteInput(
                id: $0.id,
                kind: $0.kind,
                content: $0.content,
                createdAt: $0.createdAt
            )
        }
        let boundedNotes = AskMyNotesValidation.selectNotesWithinBudget(noteInputs)
        guard !boundedNotes.isEmpty else {
            throw .failedPrecondition("Add at least one note before asking questions.")
        }

        return AskBookNotesInput(
            bookTitle: book.title,
            bookAuthor: book.author,
            question: validQuestion,
            notes: boundedNotes,
            history: AskMyNotesValidation.normalizeHistory(history)
        )
    }

    private func buildInsightInput(period: InsightsPeriodValue) throws(APIError) -> GenerateInsightInput {
        let context = modelContainer.mainContext
        let now = Date()
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: now)

        let books: [LocalBook]
        let actions: [LocalReflectionAction]
        let reflections: [LocalReflection]
        let localProfile: LocalReaderProfile?
        do {
            books = try context.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
            actions = try context.fetch(FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.deletedAt == nil }))
            reflections = try context.fetch(
                FetchDescriptor<LocalReflection>(
                    predicate: #Predicate { $0.deletedAt == nil },
                    sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
                )
            )
            localProfile = try context.fetch(FetchDescriptor<LocalReaderProfile>()).first
        } catch {
            throw .localStorageFailed("Could not read local reading data for insights.")
        }

        let overview = InsightsLocalCalculator.compute(
            books: books,
            actions: actions,
            snapshot: nil,
            period: period,
            year: currentYear,
            now: now,
            calendar: calendar
        )

        let booksByID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        let recentBooks = books
            .filter { $0.status == .read || $0.status == .reading }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(10)
            .map { "\($0.title) by \($0.author)" }

        var seenBookIDs: Set<String> = []
        var periodReflections: [StatelessPriorReflectionInput] = []
        for reflection in reflections where reflection.status == .ready {
            guard periodReflections.count < 10 else { break }
            let reflDate = reflection.generatedAt ?? reflection.updatedAt
            let inPeriod: Bool = switch period {
            case .all, .unspecified:
                true
            case .threeMonths:
                (calendar.date(byAdding: .month, value: -3, to: now)).map { reflDate >= $0 } ?? true
            case .year:
                calendar.component(.year, from: reflDate) == currentYear
            }
            guard inPeriod,
                  let summary = reflection.summaryShort?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !summary.isEmpty,
                  seenBookIDs.insert(reflection.userBookID).inserted,
                  let book = booksByID[reflection.userBookID] else {
                continue
            }
            periodReflections.append(
                StatelessPriorReflectionInput(
                    bookTitle: book.title,
                    bookAuthor: book.author,
                    summaryShort: summary
                )
            )
        }

        guard !periodReflections.isEmpty || !recentBooks.isEmpty else {
            throw .failedPrecondition("Add books and generate at least one reflection in this period first.")
        }

        return GenerateInsightInput(
            period: period,
            roleHeadline: localProfile?.roleHeadline ?? "",
            focusSkills: localProfile?.focusSkillNames ?? [],
            booksRead: Int32(overview.totals.books),
            pagesRead: Int32(overview.totals.pages),
            actionsCompleted: Int32(overview.totals.actionsCompleted),
            themes: overview.themes.prefix(5).map {
                StatelessThemeShareInput(
                    name: $0.name,
                    percentage: Int32($0.percentage),
                    bookCount: Int32($0.bookCount)
                )
            },
            recentBooks: recentBooks,
            reflections: periodReflections
        )
    }

    private nonisolated func resolveVaultCredentials() -> VaultSyncCredentials? {
        guard let userID = activeUserID.withLock({ $0 }),
              !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let stored = try? vaultKeyStore?.loadKey(for: userID) else {
            return nil
        }
        return VaultSyncCredentials(userID: userID, masterKey: stored.masterKeyData)
    }

    private func handleUnauthenticatedError() async {
        if let onUnauthenticated {
            await onUnauthenticated()
        } else {
            await wipeLocalData()
        }
    }

    private func triggerBackgroundSync() {
        Task { [weak self] in
            await self?.syncNow(ignoreBackoff: true)
        }
    }

    private func cancelAllNoteSummaries() {
        for task in inFlightNoteSummaries.values {
            task.cancel()
        }
        inFlightNoteSummaries.removeAll()
        noteSummaryTokens.removeAll()
        summarizingNoteIDs.removeAll()
    }

    private func resolveEngine() async -> SyncEngine {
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
}
