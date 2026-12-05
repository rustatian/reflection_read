import Foundation
import OSLog
import SwiftData

@ModelActor
public actor SyncEngine {
    static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "SyncEngine"
    )

    var apiClient: (any APIClientProtocol)?
    var mediaClient: (any MediaTransferClientProtocol)?
    var now: @Sendable () -> Date = { Date() }
    var dataGeneration: UInt64 = 0
    var inFlightOutboxEntryID: String?
    var inFlightOutboxEntityKey: String?
    private var inFlightSync: Task<SyncReport, Error>?

    public static func create(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async -> SyncEngine {
        await Task.detached {
            let engine = SyncEngine(modelContainer: modelContainer)
            await engine.configure(apiClient: apiClient, mediaClient: mediaClient, now: now)
            return engine
        }.value
    }

    private func configure(
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        now: @escaping @Sendable () -> Date
    ) {
        self.apiClient = apiClient
        self.mediaClient = mediaClient
        self.now = now
    }

    @discardableResult
    public func addBookLocally(
        _ mutation: AddBookMutation,
        coverURLString: String? = nil,
        customCoverLocalPath: String? = nil,
        coverUpload: BookCoverUploadMutation? = nil
    ) throws(APIError) -> String {
        let timestamp = now()
        let resolvedLocalCoverPath = coverUpload?.localFilePath ?? customCoverLocalPath
        let book = try fetchBook(id: mutation.id) ?? {
            let created = LocalBook(
                id: mutation.id,
                catalogBookID: mutation.catalogBookID,
                title: mutation.title,
                author: mutation.author,
                publishedYear: mutation.publishedYear,
                pageCount: mutation.pageCount,
                currentPage: mutation.currentPage,
                progressPercent: Self.computeProgressPercent(
                    currentPage: mutation.currentPage,
                    pageCount: mutation.pageCount,
                    status: mutation.status
                ),
                status: mutation.status,
                coverURLString: coverURLString,
                customCoverLocalPath: resolvedLocalCoverPath,
                skillNames: mutation.skills,
                startedAt: mutation.startedAt,
                finishedAt: mutation.finishedAt,
                createdAt: timestamp,
                updatedAt: timestamp
            )
            modelContext.insert(created)
            return created
        }()

        book.catalogBookID = mutation.catalogBookID
        book.title = mutation.title
        book.author = mutation.author
        book.publishedYear = mutation.publishedYear
        book.pageCount = mutation.pageCount
        book.currentPage = mutation.currentPage
        book.status = mutation.status
        book.progressPercent = Self.computeProgressPercent(
            currentPage: mutation.currentPage,
            pageCount: mutation.pageCount,
            status: mutation.status
        )
        if let coverURLString {
            book.coverURLString = coverURLString
        }
        if let resolvedLocalCoverPath {
            book.customCoverLocalPath = resolvedLocalCoverPath
        }
        book.skillNames = mutation.skills
        book.startedAt = mutation.startedAt
        book.finishedAt = mutation.finishedAt
        book.deletedAt = nil
        book.updatedAt = timestamp

        try enqueueOutbox(
            entityType: .book,
            entityID: mutation.id,
            operation: .addBook(mutation),
            timestamp: timestamp
        )
        if let coverUpload {
            try enqueueOutbox(
                entityType: .book,
                entityID: coverUpload.userBookID,
                operation: .uploadBookCover(coverUpload),
                timestamp: timestamp
            )
        }
        try saveContext()
        return mutation.id
    }

    public func enqueueBookCoverUploadLocally(_ mutation: BookCoverUploadMutation) throws(APIError) {
        let timestamp = now()
        if let book = try fetchBook(id: mutation.userBookID) {
            book.customCoverLocalPath = mutation.localFilePath
            book.updatedAt = timestamp
        }
        try enqueueOutbox(
            entityType: .book,
            entityID: mutation.userBookID,
            operation: .uploadBookCover(mutation),
            timestamp: timestamp
        )
        try saveContext()
    }

    public func updateBookLocally(_ mutation: UpdateBookMutation) throws(APIError) {
        guard let book = try fetchBook(id: mutation.id) else {
            throw .notFound("Book not found locally.")
        }

        let timestamp = now()
        if let title = mutation.title { book.title = title }
        if let author = mutation.author { book.author = author }
        switch mutation.publishedYear {
        case .unchanged: break
        case let .set(year): book.publishedYear = year
        case .clear: book.publishedYear = nil
        }
        switch mutation.pageCount {
        case .unchanged: break
        case let .set(pages): book.pageCount = pages
        case .clear: book.pageCount = nil
        }
        if let currentPage = mutation.currentPage { book.currentPage = currentPage }
        if let status = mutation.status { book.status = status }
        if let skills = mutation.skills { book.skillNames = skills }
        switch mutation.startedAt {
        case .unchanged: break
        case let .set(date): book.startedAt = date
        case .clear: book.startedAt = nil
        }
        switch mutation.finishedAt {
        case .unchanged: break
        case let .set(date): book.finishedAt = date
        case .clear: book.finishedAt = nil
        }

        book.progressPercent = Self.computeProgressPercent(
            currentPage: book.currentPage,
            pageCount: book.pageCount,
            status: book.status
        )
        book.updatedAt = timestamp

        try enqueueOutbox(
            entityType: .book,
            entityID: mutation.id,
            operation: .updateBook(mutation),
            timestamp: timestamp
        )
        try saveContext()
    }

    public func deleteBookLocally(bookID: String) throws(APIError) {
        let timestamp = now()
        let existingBook = try fetchBook(id: bookID)
        let bookKey = entityKey(.book, id: bookID)
        let isInFlightForBook = inFlightOutboxEntityKey == bookKey
        let hasSyncedOrInFlight = (existingBook?.syncSeq ?? 0) > 0 || isInFlightForBook
        var coverPathToRemove: String?

        if let existingBook {
            existingBook.deletedAt = timestamp
            existingBook.updatedAt = timestamp
            if !isInFlightForBook, let localCover = existingBook.customCoverLocalPath, !localCover.isEmpty {
                coverPathToRemove = localCover
                existingBook.customCoverLocalPath = nil
            }
        }

        let notes = try fetchNotes(forBookID: bookID)
        var audioPathsToRemove: [String] = []
        for note in notes {
            let noteKey = entityKey(.note, id: note.id)
            if note.deletedAt == nil {
                note.deletedAt = timestamp
                note.updatedAt = timestamp
            }
            if inFlightOutboxEntityKey != noteKey, let localAudio = note.localAudioPath, !localAudio.isEmpty {
                audioPathsToRemove.append(localAudio)
                note.localAudioPath = nil
            }
            try prunePendingOutbox(entityType: .note, entityID: note.id)
        }
        for reflection in try fetchReflections(forBookID: bookID) where reflection.deletedAt == nil {
            reflection.deletedAt = timestamp
            reflection.updatedAt = timestamp
        }
        let actions = try fetchActions(forBookID: bookID)
        for action in actions {
            if action.deletedAt == nil {
                action.deletedAt = timestamp
                action.updatedAt = timestamp
            }
            try prunePendingOutbox(entityType: .action, entityID: action.id)
        }

        try prunePendingOutbox(entityType: .book, entityID: bookID)

        if hasSyncedOrInFlight {
            try enqueueOutbox(
                entityType: .book,
                entityID: bookID,
                operation: .deleteBook(bookID: bookID),
                timestamp: timestamp
            )
        }
        try saveContext()
        if let coverPathToRemove {
            try? FileManager.default.removeItem(atPath: coverPathToRemove)
        }
        for audioPath in audioPathsToRemove {
            try? FileManager.default.removeItem(atPath: audioPath)
        }
    }

    @discardableResult
    public func createTextNoteLocally(_ mutation: CreateTextNoteMutation) throws(APIError) -> String {
        let timestamp = now()
        let note = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .text,
            content: mutation.content,
            transcriptionStatus: .ready,
            createdAt: mutation.createdAt,
            updatedAt: timestamp
        )
        modelContext.insert(note)
        try recomputeBookNotesCount(bookID: mutation.userBookID)

        try enqueueOutbox(
            entityType: .note,
            entityID: mutation.id,
            operation: .createTextNote(mutation),
            timestamp: timestamp
        )
        try saveContext()
        return mutation.id
    }

    @discardableResult
    public func createVoiceNoteLocally(
        _ mutation: VoiceNoteUploadMutation,
        deferUploadUntil: Date? = nil
    ) throws(APIError) -> String {
        let timestamp = now()
        let initialTranscript = mutation.localTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTranscript = !initialTranscript.isEmpty
        let initialStatus: TranscriptionStatusValue = if hasTranscript {
            .ready
        } else if deferUploadUntil != nil {
            .processing
        } else {
            .pendingUpload
        }
        let note = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .voice,
            content: initialTranscript,
            waveformPeaks: mutation.waveformPeaks,
            audioDurationSec: mutation.audioDurationSec,
            audioSizeBytes: mutation.audioSizeBytes,
            localAudioPath: mutation.localAudioPath,
            transcriptionStatus: initialStatus,
            createdAt: mutation.createdAt,
            updatedAt: timestamp
        )
        modelContext.insert(note)
        try recomputeBookNotesCount(bookID: mutation.userBookID)

        try enqueueOutbox(
            entityType: .note,
            entityID: mutation.id,
            operation: .uploadVoiceNote(mutation),
            timestamp: timestamp,
            nextRetryAt: hasTranscript ? nil : deferUploadUntil
        )
        try saveContext()
        return mutation.id
    }

    public func releaseDeferredVoiceUpload(
        noteID: String,
        failureMessage: String? = nil
    ) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            return
        }
        let timestamp = now()
        if let failureMessage, !failureMessage.isEmpty {
            note.transcriptionStatus = .failed
            note.transcriptionError = failureMessage
        } else if note.transcriptionStatus == .processing {
            note.transcriptionStatus = .pendingUpload
            note.transcriptionError = nil
        }
        note.updatedAt = timestamp

        if let (uploadEntry, _) = try pendingVoiceUploadEntry(noteID: noteID) {
            uploadEntry.nextRetryAt = nil
            uploadEntry.updatedAt = timestamp
        }
        try saveContext()
    }

    public func updateNoteLocally(noteID: String, content: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID) else {
            throw .notFound("Note not found locally.")
        }
        let timestamp = now()
        note.content = content
        if note.kind == .voice {
            note.transcriptionStatus = .ready
            note.transcriptionError = nil
        }
        note.updatedAt = timestamp

        if note.kind == .voice, let (uploadEntry, existingPayload) = try pendingVoiceUploadEntry(noteID: noteID) {
            var updatedPayload = existingPayload
            updatedPayload.localTranscript = content
            try persistVoicePayload(updatedPayload, into: uploadEntry)
            uploadEntry.status = .pending
            uploadEntry.nextRetryAt = nil
            uploadEntry.lastError = nil
            uploadEntry.updatedAt = timestamp
            try saveContext()
            return
        }

        try enqueueOutbox(
            entityType: .note,
            entityID: noteID,
            operation: .updateNote(noteID: noteID, content: content),
            timestamp: timestamp
        )
        try saveContext()
    }

    public func deleteNoteLocally(noteID: String) throws(APIError) {
        let timestamp = now()
        let existingNote = try fetchNote(id: noteID)
        let noteKey = entityKey(.note, id: noteID)
        let isInFlightForNote = inFlightOutboxEntityKey == noteKey
        let hasSyncedOrInFlight = (existingNote?.syncSeq ?? 0) > 0 || isInFlightForNote
        var audioPathToRemove: String?

        if let existingNote {
            existingNote.deletedAt = timestamp
            existingNote.updatedAt = timestamp
            if !isInFlightForNote, let localAudio = existingNote.localAudioPath, !localAudio.isEmpty {
                audioPathToRemove = localAudio
                existingNote.localAudioPath = nil
            }
            try recomputeBookNotesCount(bookID: existingNote.userBookID)
        }

        try prunePendingOutbox(entityType: .note, entityID: noteID)

        if hasSyncedOrInFlight {
            try enqueueOutbox(
                entityType: .note,
                entityID: noteID,
                operation: .deleteNote(noteID: noteID),
                timestamp: timestamp
            )
        }
        try saveContext()
        if let audioPathToRemove {
            try? FileManager.default.removeItem(atPath: audioPathToRemove)
        }
    }

    public func setNoteLocalAudioPath(noteID: String, localAudioPath: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            throw .notFound("Note not found locally.")
        }
        note.localAudioPath = localAudioPath
        try saveContext()
    }

    public func retryVoiceTranscriptionLocally(noteID: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID) else {
            throw .notFound("Note not found locally.")
        }
        guard note.kind == .voice else {
            throw .invalidArgument("Only voice notes can be transcribed.")
        }
        let timestamp = now()
        note.transcriptionStatus = .processing
        note.transcriptionError = nil
        note.updatedAt = timestamp

        if let (uploadEntry, _) = try pendingVoiceUploadEntry(noteID: noteID) {
            uploadEntry.status = .pending
            uploadEntry.nextRetryAt = nil
            uploadEntry.lastError = nil
            uploadEntry.updatedAt = timestamp
            try saveContext()
            return
        }

        try enqueueOutbox(
            entityType: .note,
            entityID: noteID,
            operation: .enqueueVoiceTranscription(noteID: noteID),
            timestamp: timestamp
        )
        try saveContext()
    }

    @discardableResult
    public func createBookActionLocally(_ mutation: CreateBookActionMutation) throws(APIError) -> String {
        let timestamp = now()
        let action = LocalReflectionAction(
            id: mutation.id,
            userBookID: mutation.userBookID,
            reflectionID: mutation.reflectionID,
            text: mutation.text,
            isCompleted: false,
            isUserEdited: true,
            sortOrder: mutation.sortOrder,
            updatedAt: timestamp
        )
        modelContext.insert(action)

        try enqueueOutbox(
            entityType: .action,
            entityID: mutation.id,
            operation: .createBookAction(mutation),
            timestamp: timestamp
        )
        try saveContext()
        return mutation.id
    }

    public func updateActionLocally(_ mutation: UpdateActionMutation) throws(APIError) {
        guard let action = try fetchAction(id: mutation.id) else {
            throw .notFound("Action not found locally.")
        }
        let timestamp = now()
        if let text = mutation.text { action.text = text }
        if let isCompleted = mutation.isCompleted {
            action.isCompleted = isCompleted
            if mutation.completedAt == .unchanged {
                action.completedAt = isCompleted ? (action.completedAt ?? timestamp) : nil
            }
        }
        switch mutation.completedAt {
        case .unchanged: break
        case let .set(date): action.completedAt = date
        case .clear: action.completedAt = nil
        }
        if let isUserEdited = mutation.isUserEdited { action.isUserEdited = isUserEdited }
        if let sortOrder = mutation.sortOrder { action.sortOrder = sortOrder }
        action.updatedAt = timestamp

        try enqueueOutbox(
            entityType: .action,
            entityID: mutation.id,
            operation: .updateAction(mutation),
            timestamp: timestamp
        )
        try saveContext()
    }

    public func deleteActionLocally(actionID: String) throws(APIError) {
        let timestamp = now()
        let existingAction = try fetchAction(id: actionID)
        let hasSyncedOrInFlight = (existingAction?.syncSeq ?? 0) > 0
            || inFlightOutboxEntityKey == entityKey(.action, id: actionID)

        if let existingAction {
            existingAction.deletedAt = timestamp
            existingAction.updatedAt = timestamp
        }

        try prunePendingOutbox(entityType: .action, entityID: actionID)

        if hasSyncedOrInFlight {
            try enqueueOutbox(
                entityType: .action,
                entityID: actionID,
                operation: .deleteAction(actionID: actionID),
                timestamp: timestamp
            )
        }
        try saveContext()
    }

    public func updateProfileLocally(
        _ mutation: UpdateMeMutation,
        fallbackProfile: ReaderProfile? = nil
    ) throws(APIError) {
        let timestamp = now()
        let profile: LocalReaderProfile
        if let existing = try fetchFirstProfile() {
            profile = existing
        } else if let fallbackProfile {
            let inserted = LocalReaderProfile(id: fallbackProfile.id, displayName: fallbackProfile.displayName)
            inserted.roleHeadline = fallbackProfile.roleHeadline
            inserted.bio = fallbackProfile.bio
            inserted.avatarURLString = fallbackProfile.avatarURL?.absoluteString
            inserted.focusSkillNames = fallbackProfile.focusSkills.filter { $0.deletedAt == nil }.map(\.name)
            inserted.aiConsentAt = fallbackProfile.aiConsentAt
            inserted.voiceMinutesUsed = fallbackProfile.quota.voiceMinutesUsed
            inserted.voiceMinutesLimit = fallbackProfile.quota.voiceMinutesLimit
            inserted.reflectionsUsed = fallbackProfile.quota.reflectionsUsed
            inserted.reflectionsLimit = fallbackProfile.quota.reflectionsLimit
            inserted.periodResetsAt = fallbackProfile.quota.periodResetsAt
            modelContext.insert(inserted)
            profile = inserted
        } else {
            let inserted = LocalReaderProfile(id: "me", displayName: mutation.displayName ?? "")
            modelContext.insert(inserted)
            profile = inserted
        }

        if let displayName = mutation.displayName { profile.displayName = displayName }
        switch mutation.roleHeadline {
        case .unchanged: break
        case let .set(headline): profile.roleHeadline = headline
        case .clear: profile.roleHeadline = nil
        }
        switch mutation.bio {
        case .unchanged: break
        case let .set(bio): profile.bio = bio
        case .clear: profile.bio = nil
        }
        if let focusSkills = mutation.focusSkills {
            profile.focusSkillNames = focusSkills
        }
        profile.updatedAt = timestamp

        try enqueueOutbox(
            entityType: .profile,
            entityID: "me",
            operation: .updateMe(mutation),
            timestamp: timestamp
        )
        try saveContext()
    }

    public func applyGeneratedReflection(_ result: GenerateReflectionResult) throws(APIError) {
        let pendingKeys = try activePendingEntityKeys(excludingEntryID: nil)
        try applyRemoteReflection(result.reflection)
        for action in result.actions {
            try applyRemoteAction(action, pendingEntityKeys: pendingKeys)
        }
        try saveContext()
    }

    public func applyInsightSnapshot(_ snapshot: InsightSnapshotDTO) throws(APIError) {
        try applyRemoteInsightSnapshot(snapshot)
        try saveContext()
    }

    public func applyUpdatedProfile(_ profile: ReaderProfile) throws(APIError) {
        let pendingKeys = try activePendingEntityKeys(excludingEntryID: nil)
        try upsertProfile(profile, pendingEntityKeys: pendingKeys)
        try upsertEntitlement(profile.entitlement)
        try saveContext()
    }

    public func currentGeneration() -> UInt64 {
        dataGeneration
    }

    public func applyBillingSync(
        _ result: BillingSyncResult,
        expectedGeneration: UInt64? = nil
    ) throws(APIError) {
        if let expectedGeneration {
            try ensureActiveGeneration(expectedGeneration)
        }
        try upsertEntitlement(result.entitlement)
        if let profile = try fetchFirstProfile() {
            profile.voiceMinutesUsed = result.quota.voiceMinutesUsed
            profile.voiceMinutesLimit = result.quota.voiceMinutesLimit
            profile.reflectionsUsed = result.quota.reflectionsUsed
            profile.reflectionsLimit = result.quota.reflectionsLimit
            profile.periodResetsAt = result.quota.periodResetsAt
        }
        try saveContext()
    }

    public func syncNow(ignoreBackoff: Bool = false) async throws(APIError) -> SyncReport {
        if let existing = inFlightSync {
            let report = try await awaitSyncTask(existing)
            if !ignoreBackoff {
                return report
            }
            if let nextExisting = inFlightSync {
                return try await awaitSyncTask(nextExisting)
            }
        }

        let generation = dataGeneration
        let task = Task<SyncReport, Error> {
            try await self.runSyncPass(ignoreBackoff: ignoreBackoff, generation: generation)
        }
        inFlightSync = task

        do {
            let report = try await awaitSyncTask(task)
            clearInFlightSyncIfMatching(task)
            return report
        } catch {
            clearInFlightSyncIfMatching(task)
            throw error
        }
    }

    public func currentCursor() throws(APIError) -> Int64 {
        try fetchSyncState()?.cursor ?? 0
    }

    public func pendingOutboxCount() throws(APIError) -> Int {
        let pendingRaw = OutboxStatus.pending.rawValue
        let awaitingRaw = OutboxStatus.awaitingConsent.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw || $0.statusRaw == awaitingRaw }
        )
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw .localStorageFailed("Could not count pending outbox items.")
        }
    }

    public func wipeAllLocalData() throws(APIError) {
        dataGeneration &+= 1
        inFlightSync?.cancel()
        inFlightSync = nil

        do {
            // Collect local media file paths before deleting SwiftData records so GDPR wipe removes cached audio and covers on disk.
            let audioPaths = try modelContext.fetch(FetchDescriptor<LocalNote>()).compactMap(\.localAudioPath)
            let coverPaths = try modelContext.fetch(FetchDescriptor<LocalBook>()).compactMap(\.customCoverLocalPath)

            try modelContext.delete(model: LocalBook.self)
            try modelContext.delete(model: LocalSkill.self)
            try modelContext.delete(model: LocalNote.self)
            try modelContext.delete(model: LocalReflection.self)
            try modelContext.delete(model: LocalReflectionAction.self)
            try modelContext.delete(model: LocalInsightSnapshot.self)
            try modelContext.delete(model: LocalEntitlement.self)
            try modelContext.delete(model: LocalReaderProfile.self)
            try modelContext.delete(model: LocalOutboxEntry.self)
            try modelContext.delete(model: LocalSyncState.self)
            try modelContext.save()

            let fileManager = FileManager.default
            for path in Set(audioPaths + coverPaths) where !path.isEmpty {
                try? fileManager.removeItem(atPath: path)
            }
        } catch {
            throw .localStorageFailed("Failed to wipe local SwiftData store.")
        }
    }

    private func runSyncPass(ignoreBackoff: Bool, generation: UInt64) async throws(APIError) -> SyncReport {
        guard let apiClient, let mediaClient else {
            throw .unavailable("Sync engine is not configured.")
        }

        let flushedCount = try await flushOutbox(
            apiClient: apiClient,
            mediaClient: mediaClient,
            ignoreBackoff: ignoreBackoff,
            generation: generation
        )
        try ensureActiveGeneration(generation)

        let (pulledPages, finalCursor, syncedProfile) = try await pullDeltas(
            apiClient: apiClient,
            generation: generation
        )
        try ensureActiveGeneration(generation)

        return SyncReport(
            flushedCount: flushedCount,
            pulledPages: pulledPages,
            finalCursor: finalCursor,
            pendingOutboxCount: try pendingOutboxCount(),
            syncedProfile: syncedProfile
        )
    }

    private func clearInFlightSyncIfMatching(_ task: Task<SyncReport, Error>) {
        if inFlightSync == task {
            inFlightSync = nil
        }
    }

    private func awaitSyncTask(_ task: Task<SyncReport, Error>) async throws(APIError) -> SyncReport {
        do {
            return try await task.value
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Sync failed.")
        }
    }

    func ensureActiveGeneration(_ generation: UInt64) throws(APIError) {
        guard !Task.isCancelled, dataGeneration == generation else {
            throw .cancelled
        }
    }

    func saveContext() throws(APIError) {
        do {
            try modelContext.save()
        } catch {
            Self.logger.error("SwiftData save failed: \(error.localizedDescription, privacy: .private)")
            throw .localStorageFailed("Failed to persist local data.")
        }
    }

    static func computeProgressPercent(
        currentPage: Int,
        pageCount: Int?,
        status: ReadingStatusValue
    ) -> Int {
        if status == .read {
            return 100
        }
        guard let pageCount, pageCount > 0, currentPage > 0 else {
            return 0
        }
        if currentPage >= pageCount {
            return 100
        }
        return min(100, max(0, Int((Double(currentPage) * 100.0 / Double(pageCount)).rounded())))
    }
}
