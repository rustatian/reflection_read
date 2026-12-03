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

    private let modelContainer: ModelContainer
    private let apiClient: any APIClientProtocol
    private let mediaClient: any MediaTransferClientProtocol
    private let coverFileStore: BookCoverFileStore
    private let voiceAudioFileStore: VoiceAudioFileStore
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var activeSyncCount = 0

    init(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        coverFileStore: BookCoverFileStore = .shared,
        voiceAudioFileStore: VoiceAudioFileStore = .shared
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.mediaClient = mediaClient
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
