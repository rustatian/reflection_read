import Foundation
import Network
import Observation
import OSLog
import ReflectionReadCore
import SwiftData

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
    var onUnauthenticated: (@MainActor () async -> Void)?
    var onProfileSynced: (@MainActor (ReaderProfile) -> Void)?

    private let modelContainer: ModelContainer
    private let apiClient: any APIClientProtocol
    private let aiClient: (any AiAPIClientProtocol)?
    private let mediaClient: any MediaTransferClientProtocol
    private let speechTranscriber: any OnDeviceSpeechTranscribing
    private let coverFileStore: BookCoverFileStore
    private let voiceAudioFileStore: VoiceAudioFileStore
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var activeSyncCount = 0

    init(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        aiClient: (any AiAPIClientProtocol)? = nil,
        mediaClient: any MediaTransferClientProtocol,
        speechTranscriber: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared,
        coverFileStore: BookCoverFileStore = .shared,
        voiceAudioFileStore: VoiceAudioFileStore = .shared
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.aiClient = aiClient ?? (apiClient as? any AiAPIClientProtocol)
        self.mediaClient = mediaClient
        self.speechTranscriber = speechTranscriber
        self.coverFileStore = coverFileStore
        self.voiceAudioFileStore = voiceAudioFileStore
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

    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        do {
            return try await apiClient.searchBooks(query: query, isbn: isbn, limit: limit)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }
    }

    func suggestSkills(
        catalogBookID: String?,
        title: String,
        author: String,
        subjects: [String]
    ) async throws(APIError) -> [String] {
        do {
            if let aiClient {
                return try await aiClient.suggestBookSkills(
                    title: title,
                    author: author,
                    subjects: subjects
                )
            }
            return try await apiClient.suggestSkills(
                catalogBookID: catalogBookID,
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
    func createVoiceNote(_ mutation: VoiceNoteUploadMutation) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let noteID = try await syncEngine.createVoiceNoteLocally(mutation)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
        return noteID
    }

    @discardableResult
    func stageVoiceNote(
        _ mutation: VoiceNoteUploadMutation,
        deferUploadFor seconds: TimeInterval
    ) async throws(APIError) -> String {
        let syncEngine = await resolveEngine()
        let noteID = try await syncEngine.createVoiceNoteLocally(
            mutation,
            deferUploadUntil: Date().addingTimeInterval(seconds)
        )
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        return noteID
    }

    func releaseDeferredVoiceUpload(
        noteID: String,
        failureMessage: String? = nil
    ) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.releaseDeferredVoiceUpload(noteID: noteID, failureMessage: failureMessage)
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
        let syncEngine = await resolveEngine()
        try await syncEngine.deleteNoteLocally(noteID: noteID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func retryVoiceTranscription(noteID: String) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.retryVoiceTranscriptionLocally(noteID: noteID)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func downloadVoiceNoteAudio(noteID: String) async throws(APIError) -> URL {
        let signedURL: SignedAudioURL
        do {
            signedURL = try await apiClient.getNoteAudioURL(noteID: noteID)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let destinationURL: URL
        do {
            destinationURL = try voiceAudioFileStore.audioFileURL(noteID: noteID)
        } catch {
            throw .localStorageFailed("Could not prepare local audio cache.")
        }

        try await mediaClient.downloadFile(from: signedURL.audioURL, to: destinationURL)
        try? voiceAudioFileStore.applyProtection(to: destinationURL)

        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.setNoteLocalAudioPath(noteID: noteID, localAudioPath: destinationURL.path)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
        return destinationURL
    }

    func generateBookReflection(userBookID: String) async throws(APIError) -> GenerateReflectionResult {
        let syncEngine = await resolveEngine()
        if (try? await syncEngine.pendingOutboxCount()) ?? 0 > 0 {
            do {
                let report = try await syncEngine.syncNow(ignoreBackoff: true)
                pendingOutboxCount = report.pendingOutboxCount
                lastSyncedAt = Date()
            } catch .unauthenticated {
                await handleUnauthenticatedError()
                throw .unauthenticated
            }
        }

        let result: GenerateReflectionResult
        do {
            result = try await apiClient.generateBookReflection(
                userBookID: userBookID,
                idempotencyKey: UUIDv7.generate()
            )
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        try await syncEngine.applyGeneratedReflection(result)
        return result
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

    func fetchInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO {
        let overview: InsightsOverviewDTO
        do {
            overview = try await apiClient.getInsights(period: period, year: year)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        if let snapshot = overview.snapshot {
            let syncEngine = await resolveEngine()
            try? await syncEngine.applyInsightSnapshot(snapshot)
        }
        return overview
    }

    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult {
        let syncEngine = await resolveEngine()
        if (try? await syncEngine.pendingOutboxCount()) ?? 0 > 0 {
            do {
                let report = try await syncEngine.syncNow(ignoreBackoff: true)
                pendingOutboxCount = report.pendingOutboxCount
                lastSyncedAt = Date()
            } catch .unauthenticated {
                await handleUnauthenticatedError()
                throw .unauthenticated
            }
        }

        let result: RefreshInsightsResult
        do {
            result = try await apiClient.refreshInsights(period: period)
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        if let snapshot = result.snapshot {
            try? await syncEngine.applyInsightSnapshot(snapshot)
        }
        return result
    }

    func updateProfile(_ mutation: UpdateMeMutation, fallbackProfile: ReaderProfile? = nil) async throws(APIError) {
        let syncEngine = await resolveEngine()
        try await syncEngine.updateProfileLocally(mutation, fallbackProfile: fallbackProfile)
        if let count = try? await syncEngine.pendingOutboxCount() {
            pendingOutboxCount = count
        }
        triggerBackgroundSync()
    }

    func uploadAvatar(jpegData: Data) async throws(APIError) -> ReaderProfile {
        let uploadInfo: SignedUploadInfo
        do {
            uploadInfo = try await apiClient.initAvatarUpload(
                contentType: "image/jpeg",
                sizeBytes: Int64(jpegData.count)
            )
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let tempURL = FileManager.default.temporaryDirectory.appending(path: "avatar-\(UUIDv7.generate()).jpg")
        do {
            try jpegData.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw .localStorageFailed("Could not prepare avatar image for upload.")
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await mediaClient.uploadFile(from: tempURL, to: uploadInfo)

        let updatedProfile: ReaderProfile
        do {
            updatedProfile = try await apiClient.updateMe(
                UpdateMeMutation(avatarGCSKey: .set(uploadInfo.objectKey))
            )
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }

        let syncEngine = await resolveEngine()
        try? await syncEngine.applyUpdatedProfile(updatedProfile)
        return updatedProfile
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

    func exportMyData() async throws(APIError) -> DataExportArchive {
        do {
            return try await apiClient.exportMyData()
        } catch .unauthenticated {
            await handleUnauthenticatedError()
            throw .unauthenticated
        }
    }

    func applyUpdatedProfile(_ profile: ReaderProfile) async {
        let syncEngine = await resolveEngine()
        try? await syncEngine.applyUpdatedProfile(profile)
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
            let report = try await syncEngine.syncNow(ignoreBackoff: ignoreBackoff)
            pendingOutboxCount = report.pendingOutboxCount
            lastSyncedAt = Date()
            if let syncedProfile = report.syncedProfile {
                onProfileSynced?(syncedProfile)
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
        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.wipeAllLocalData()
            pendingOutboxCount = 0
            lastSyncedAt = nil
        } catch {
            Self.logger.error("Local store wipe failed: \(error.localizedDescription, privacy: .private)")
        }
        coverFileStore.wipeAllStoredCovers()
        voiceAudioFileStore.wipeAllStoredAudio()
        DataExportFileWriter.wipeAllTemporaryExports()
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

    private func resolveEngine() async -> SyncEngine {
        if let engineTask {
            return await engineTask.value
        }
        let container = modelContainer
        let api = apiClient
        let media = mediaClient
        let task = Task<SyncEngine, Never> {
            await SyncEngine.create(
                modelContainer: container,
                apiClient: api,
                mediaClient: media
            )
        }
        engineTask = task
        return await task.value
    }
}
