import Foundation
import OSLog
import SwiftData
import Synchronization

@ModelActor
public actor SyncEngine {
    private struct InFlightSync {
        let token: UInt64
        let ignoreBackoff: Bool
        let startMutationVersion: UInt64
        let task: Task<SyncReport, Error>
    }

    private enum SyncWaiterState {
        case idle
        case waiting(CheckedContinuation<SyncReport, Error>)
        case completed(Result<SyncReport, Error>)
        case cancelled
    }

    static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "SyncEngine"
    )

    var apiClient: (any APIClientProtocol)?
    var mediaClient: (any MediaTransferClientProtocol)?
    var vaultCredentialsProvider: @Sendable () async -> VaultSyncCredentials? = { nil }
    var now: @Sendable () -> Date = { Date() }
    var dataGeneration: UInt64 = 0
    var cancelGeneration: UInt64 = 0
    // Track the server revision separately because LocalReaderProfile.updatedAt tracks encrypted edits.
    var latestAccountUpdate = Date.distantPast
    var mutationVersion: UInt64 = 0
    var inFlightOutboxEntryIDs: Set<String> = []
    var inFlightOutboxEntityKeys: Set<String> = []
    private var inFlightSyncToken: UInt64 = 0
    private var inFlightSync: InFlightSync?

    public static func create(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        vaultCredentialsProvider: @escaping @Sendable () async -> VaultSyncCredentials? = { nil },
        now: @escaping @Sendable () -> Date = { Date() }
    ) async -> SyncEngine {
        await Task.detached {
            let engine = SyncEngine(modelContainer: modelContainer)
            await engine.configure(
                apiClient: apiClient,
                mediaClient: mediaClient,
                vaultCredentialsProvider: vaultCredentialsProvider,
                now: now
            )
            return engine
        }.value
    }

    private func configure(
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        vaultCredentialsProvider: @escaping @Sendable () async -> VaultSyncCredentials?,
        now: @escaping @Sendable () -> Date
    ) {
        self.apiClient = apiClient
        self.mediaClient = mediaClient
        self.vaultCredentialsProvider = vaultCredentialsProvider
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
        let newCoverBlobID = coverUpload != nil ? UUIDv7.generate(now: timestamp) : nil

        let book =
            try fetchBook(id: mutation.id)
            ?? {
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
                    customCoverBlobID: newCoverBlobID,
                    skillNames: mutation.skills,
                    startedAt: mutation.startedAt,
                    finishedAt: mutation.finishedAt,
                    createdAt: timestamp,
                    updatedAt: timestamp
                )
                modelContext.insert(created)
                return created
            }()

        let previousCoverBlobID = book.customCoverBlobID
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
        if let newCoverBlobID {
            book.customCoverBlobID = newCoverBlobID
        }
        book.skillNames = mutation.skills
        book.startedAt = mutation.startedAt
        book.finishedAt = mutation.finishedAt
        book.deletedAt = nil
        book.updatedAt = timestamp

        if let coverUpload, let newCoverBlobID {
            if let previousCoverBlobID, previousCoverBlobID != newCoverBlobID {
                try scheduleBlobDeletion(blobID: previousCoverBlobID, timestamp: timestamp)
            }
            try enqueueOutbox(
                entityType: .blob,
                entityID: newCoverBlobID,
                operation: .uploadEncryptedBlob(
                    EncryptedBlobUploadPayload(
                        blobID: newCoverBlobID,
                        targetEntityType: .book,
                        targetEntityID: mutation.id,
                        localFilePath: coverUpload.localFilePath
                    )
                ),
                timestamp: timestamp
            )
        }
        try enqueueRecordUpsert(entityType: .book, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    public func setBookCustomCoverLocalPath(bookID: String, localPath: String) throws(APIError) {
        guard let book = try fetchBook(id: bookID), book.deletedAt == nil else {
            throw .notFound("Book not found locally.")
        }
        book.customCoverLocalPath = localPath
        try saveContext()
    }

    public func updateBookLocally(_ mutation: UpdateBookMutation) throws(APIError) {
        guard let book = try fetchBook(id: mutation.id), book.deletedAt == nil else {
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

        try enqueueRecordUpsert(entityType: .book, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
    }

    public func deleteBookLocally(bookID: String) throws(APIError) {
        let timestamp = now()
        let existingBook = try fetchBook(id: bookID)
        var filesToRemove: [String] = []

        if let existingBook {
            try collectMediaDeletion(
                blobID: existingBook.customCoverBlobID,
                entityKey: entityKey(.book, id: bookID),
                localPath: &existingBook.customCoverLocalPath,
                timestamp: timestamp,
                filesToRemove: &filesToRemove
            )
        }

        for note in try fetchNotes(forBookID: bookID) where note.deletedAt == nil {
            try collectMediaDeletion(
                blobID: note.audioBlobID,
                entityKey: entityKey(.note, id: note.id),
                localPath: &note.localAudioPath,
                timestamp: timestamp,
                filesToRemove: &filesToRemove
            )
            try softDeleteAndEnqueueRecord(note, entityType: .note, recordID: note.id, timestamp: timestamp)
        }

        for reflection in try fetchReflections(forBookID: bookID) where reflection.deletedAt == nil {
            try softDeleteAndEnqueueRecord(
                reflection, entityType: .reflection, recordID: reflection.id, timestamp: timestamp)
        }

        for action in try fetchActions(forBookID: bookID) where action.deletedAt == nil {
            try softDeleteAndEnqueueRecord(action, entityType: .action, recordID: action.id, timestamp: timestamp)
        }

        for answer in try fetchReflectAnswers(forBookID: bookID) where answer.deletedAt == nil {
            try softDeleteAndEnqueueRecord(
                answer, entityType: .reflectAnswer, recordID: answer.id, timestamp: timestamp)
        }

        for quote in try fetchQuotes(forBookID: bookID) where quote.deletedAt == nil {
            try softDeleteAndEnqueueRecord(quote, entityType: .quote, recordID: quote.id, timestamp: timestamp)
        }

        for askThread in try fetchAskNoteThreads(forBookID: bookID) where askThread.deletedAt == nil {
            try softDeleteAndEnqueueRecord(
                askThread,
                entityType: .askNoteThread,
                recordID: askThread.id,
                timestamp: timestamp
            )
        }

        for askMessage in try fetchAskNoteMessages(forBookID: bookID) where askMessage.deletedAt == nil {
            try softDeleteAndEnqueueRecord(
                askMessage,
                entityType: .askNoteMessage,
                recordID: askMessage.id,
                timestamp: timestamp
            )
        }

        try softDeleteAndEnqueueRecord(existingBook, entityType: .book, recordID: bookID, timestamp: timestamp)
        try saveContext()

        for path in Set(filesToRemove) where !path.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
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
            updatedAt: timestamp,
            contentUpdatedAt: timestamp
        )
        modelContext.insert(note)
        try recomputeBookNotesCount(bookID: mutation.userBookID)

        try enqueueRecordUpsert(entityType: .note, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    @discardableResult
    public func createVoiceNoteLocally(
        _ mutation: VoiceNoteUploadMutation,
        isTranscribing: Bool = false
    ) throws(APIError) -> String {
        let timestamp = now()
        let initialTranscript = mutation.localTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTranscript = !initialTranscript.isEmpty
        let initialStatus: TranscriptionStatusValue =
            if hasTranscript {
                .ready
            } else if isTranscribing {
                .processing
            } else {
                .failed
            }
        let blobID = UUIDv7.generate(now: timestamp)
        let note = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .voice,
            content: initialTranscript,
            waveformPeaks: mutation.waveformPeaks,
            audioDurationSec: mutation.audioDurationSec,
            audioSizeBytes: mutation.audioSizeBytes,
            localAudioPath: mutation.localAudioPath,
            audioBlobID: blobID,
            transcriptionStatus: initialStatus,
            createdAt: mutation.createdAt,
            updatedAt: timestamp,
            contentUpdatedAt: hasTranscript ? timestamp : nil
        )
        modelContext.insert(note)
        try recomputeBookNotesCount(bookID: mutation.userBookID)

        try enqueueOutbox(
            entityType: .blob,
            entityID: blobID,
            operation: .uploadEncryptedBlob(
                EncryptedBlobUploadPayload(
                    blobID: blobID,
                    targetEntityType: .note,
                    targetEntityID: mutation.id,
                    localFilePath: mutation.localAudioPath
                )
            ),
            timestamp: timestamp
        )
        try enqueueRecordUpsert(entityType: .note, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    public func markVoiceTranscriptionProcessingLocally(noteID: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            throw .notFound("Note not found locally.")
        }
        guard note.kind == .voice else {
            throw .invalidArgument("Only voice notes can be transcribed.")
        }
        note.transcriptionStatus = .processing
        note.transcriptionError = nil
        note.updatedAt = now()
        try saveContext()
    }

    public func markVoiceTranscriptionFailedLocally(noteID: String, message: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            return
        }
        let timestamp = now()
        note.transcriptionStatus = .failed
        note.transcriptionError = message
        note.updatedAt = timestamp
        try enqueueRecordUpsert(entityType: .note, recordID: noteID, timestamp: timestamp)
        try saveContext()
    }

    public func updateNoteLocally(noteID: String, content: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            throw .notFound("Note not found locally.")
        }
        let timestamp = now()
        if note.content != content {
            note.aiSummary = nil
            note.contentUpdatedAt = timestamp
        } else if note.contentUpdatedAt == nil {
            note.contentUpdatedAt = note.updatedAt
        }
        note.content = content
        if note.kind == .voice {
            note.transcriptionStatus = .ready
            note.transcriptionError = nil
        }
        note.updatedAt = timestamp

        try enqueueRecordUpsert(entityType: .note, recordID: noteID, timestamp: timestamp)
        try saveContext()
    }

    public func saveNoteSummaryLocally(noteID: String, summary: String, expectedContent: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            return
        }
        guard note.content == expectedContent else {
            return
        }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        let timestamp = now()
        if note.contentUpdatedAt == nil {
            note.contentUpdatedAt = note.updatedAt
        }
        note.aiSummary = trimmed
        note.updatedAt = timestamp

        try enqueueRecordUpsert(entityType: .note, recordID: noteID, timestamp: timestamp)
        try saveContext()
    }

    public func deleteNoteLocally(noteID: String) throws(APIError) {
        let timestamp = now()
        let existingNote = try fetchNote(id: noteID)
        var filesToRemove: [String] = []

        if let existingNote {
            try collectMediaDeletion(
                blobID: existingNote.audioBlobID,
                entityKey: entityKey(.note, id: noteID),
                localPath: &existingNote.localAudioPath,
                timestamp: timestamp,
                filesToRemove: &filesToRemove
            )
        }
        try softDeleteAndEnqueueRecord(existingNote, entityType: .note, recordID: noteID, timestamp: timestamp)
        if let existingNote {
            try recomputeBookNotesCount(bookID: existingNote.userBookID)
            try pruneReflectionThemesAfterNoteDeletion(
                bookID: existingNote.userBookID,
                deletedNoteID: noteID,
                timestamp: timestamp,
                enqueueSync: true
            )
        }
        try saveContext()
        for path in Set(filesToRemove) where !path.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    public func setNoteLocalAudioPath(noteID: String, localAudioPath: String) throws(APIError) {
        guard let note = try fetchNote(id: noteID), note.deletedAt == nil else {
            throw .notFound("Note not found locally.")
        }
        note.localAudioPath = localAudioPath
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
            confirmationState: .confirmed,
            sortOrder: mutation.sortOrder,
            updatedAt: timestamp
        )
        modelContext.insert(action)

        try enqueueRecordUpsert(entityType: .action, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    public func updateActionLocally(_ mutation: UpdateActionMutation) throws(APIError) {
        guard let action = try fetchAction(id: mutation.id), action.deletedAt == nil else {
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
        if mutation.text != nil || mutation.isCompleted == true || mutation.isUserEdited == true {
            action.confirmationState = .confirmed
        }
        if let sortOrder = mutation.sortOrder { action.sortOrder = sortOrder }
        action.updatedAt = timestamp

        try enqueueRecordUpsert(entityType: .action, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
    }

    public func deleteActionLocally(actionID: String) throws(APIError) {
        let timestamp = now()
        let existingAction = try fetchAction(id: actionID)
        try softDeleteAndEnqueueRecord(existingAction, entityType: .action, recordID: actionID, timestamp: timestamp)
        try saveContext()
    }

    @discardableResult
    public func createQuoteLocally(_ mutation: CreateQuoteMutation) throws(APIError) -> String {
        let timestamp = now()
        let quote = LocalQuote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            text: mutation.text,
            location: mutation.location,
            note: mutation.note,
            createdAt: mutation.createdAt,
            updatedAt: timestamp
        )
        modelContext.insert(quote)

        try enqueueRecordUpsert(entityType: .quote, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    public func updateQuoteLocally(_ mutation: UpdateQuoteMutation) throws(APIError) {
        guard let quote = try fetchQuote(id: mutation.id), quote.deletedAt == nil else {
            throw .notFound("Quote not found locally.")
        }
        let timestamp = now()
        quote.text = mutation.text
        quote.location = mutation.location
        quote.note = mutation.note
        quote.updatedAt = timestamp

        try enqueueRecordUpsert(entityType: .quote, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
    }

    public func deleteQuoteLocally(quoteID: String) throws(APIError) {
        let timestamp = now()
        let existingQuote = try fetchQuote(id: quoteID)
        try softDeleteAndEnqueueRecord(existingQuote, entityType: .quote, recordID: quoteID, timestamp: timestamp)
        try saveContext()
    }

    @discardableResult
    public func saveAskBookNotesExchangeLocally(
        _ mutation: SaveAskBookNotesExchangeMutation
    ) throws(APIError) -> SavedAskBookNotesExchange {
        guard let book = try fetchBook(id: mutation.userBookID), book.deletedAt == nil else {
            throw .notFound("Book not found locally.")
        }

        let nowDate = now()
        let answerCreatedAt = max(
            mutation.answerCreatedAt ?? nowDate,
            mutation.questionCreatedAt.addingTimeInterval(0.001)
        )
        let updatedAt = max(nowDate, answerCreatedAt)
        let resolvedThreadID =
            mutation.adoptLegacyMessages
            ? AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: mutation.userBookID)
            : mutation.threadID

        let legacyMessagesToAdopt =
            mutation.adoptLegacyMessages
            ? try fetchLegacyUnthreadedMessages(forBookID: mutation.userBookID)
            : []

        let thread = try upsertThreadForExchange(
            threadID: resolvedThreadID,
            userBookID: mutation.userBookID,
            initialThreadTitle: mutation.initialThreadTitle,
            question: mutation.question,
            questionCreatedAt: mutation.questionCreatedAt,
            adoptedMessages: legacyMessagesToAdopt,
            updatedAt: updatedAt
        )
        try enqueueRecordUpsert(
            entityType: .askNoteThread,
            recordID: resolvedThreadID,
            timestamp: thread.updatedAt
        )

        try adoptLegacyMessages(legacyMessagesToAdopt, intoThreadID: resolvedThreadID, updatedAt: updatedAt)

        let questionMessage = LocalAskNoteMessage(
            id: mutation.questionMessageID,
            userBookID: mutation.userBookID,
            threadID: resolvedThreadID,
            role: .user,
            text: mutation.question,
            createdAt: mutation.questionCreatedAt,
            updatedAt: updatedAt
        )
        let answerMessage = LocalAskNoteMessage(
            id: mutation.answerMessageID,
            userBookID: mutation.userBookID,
            threadID: resolvedThreadID,
            role: .assistant,
            text: mutation.result.answer,
            directQuotes: mutation.result.directQuotes,
            relatedNoteIDs: mutation.result.relatedNoteIDs,
            insufficientNotes: mutation.result.insufficientNotes,
            createdAt: answerCreatedAt,
            updatedAt: updatedAt
        )
        modelContext.insert(questionMessage)
        modelContext.insert(answerMessage)

        try enqueueRecordUpsert(
            entityType: .askNoteMessage,
            recordID: mutation.questionMessageID,
            timestamp: updatedAt
        )
        try enqueueRecordUpsert(
            entityType: .askNoteMessage,
            recordID: mutation.answerMessageID,
            timestamp: updatedAt
        )
        try saveContext()

        return SavedAskBookNotesExchange(
            userBookID: mutation.userBookID,
            threadID: resolvedThreadID,
            threadTitle: thread.title,
            questionMessageID: mutation.questionMessageID,
            question: mutation.question,
            questionCreatedAt: mutation.questionCreatedAt,
            answerMessageID: mutation.answerMessageID,
            result: mutation.result,
            answerCreatedAt: answerCreatedAt
        )
    }

    @discardableResult
    public func renameAskBookNotesThreadLocally(
        userBookID: String,
        threadID: String?,
        title: String
    ) throws(APIError) -> String {
        let cleanTitle: String
        switch AskMyNotesThreadTitle.validate(title) {
        case let .success(validated):
            cleanTitle = validated
        case let .failure(validationError):
            throw .invalidArgument(validationError.localizedDescription)
        }

        guard let book = try fetchBook(id: userBookID), book.deletedAt == nil else {
            throw .notFound("Book not found locally.")
        }

        let timestamp = now()
        if let threadID {
            let matchingMessages = try fetchAskNoteMessages(forBookID: userBookID)
                .filter { $0.threadID == threadID && $0.deletedAt == nil }
            if let existingThread = try fetchAskNoteThread(id: threadID) {
                let isRemotePlaceholder = existingThread.userBookID.isEmpty && existingThread.deletedAt != nil
                guard existingThread.userBookID == userBookID || isRemotePlaceholder else {
                    throw .notFound("Chat not found locally.")
                }
                if let deletedAt = existingThread.deletedAt {
                    let hasPostTombstoneMessages = matchingMessages.contains { $0.updatedAt > deletedAt }
                    guard hasPostTombstoneMessages else {
                        throw .notFound("Chat not found locally.")
                    }
                    existingThread.deletedAt = nil
                    if isRemotePlaceholder {
                        existingThread.userBookID = userBookID
                    }
                }
                existingThread.title = cleanTitle
                existingThread.updatedAt = max(timestamp, existingThread.updatedAt)
                try enqueueRecordUpsert(
                    entityType: .askNoteThread,
                    recordID: existingThread.id,
                    timestamp: existingThread.updatedAt
                )
                try saveContext()
                return existingThread.id
            }

            guard !matchingMessages.isEmpty else {
                throw .notFound("Chat not found locally.")
            }
            let createdAt = matchingMessages.map(\.createdAt).min() ?? timestamp
            let updatedAt = max(timestamp, matchingMessages.map(\.updatedAt).max() ?? timestamp)
            let createdThread = LocalAskNoteThread(
                id: threadID,
                userBookID: userBookID,
                title: cleanTitle,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
            modelContext.insert(createdThread)
            try enqueueRecordUpsert(
                entityType: .askNoteThread,
                recordID: threadID,
                timestamp: updatedAt
            )
            try saveContext()
            return threadID
        }

        let legacyMessages = try fetchLegacyUnthreadedMessages(forBookID: userBookID)
        guard !legacyMessages.isEmpty else {
            throw .notFound("Chat not found locally.")
        }

        let legacyThreadID = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: userBookID)
        let updatedAt = max(timestamp, legacyMessages.map(\.updatedAt).max() ?? timestamp)
        let threadUpdatedAt: Date
        if let existingThread = try fetchAskNoteThread(id: legacyThreadID) {
            existingThread.userBookID = userBookID
            existingThread.title = cleanTitle
            existingThread.deletedAt = nil
            existingThread.updatedAt = max(updatedAt, existingThread.updatedAt)
            threadUpdatedAt = existingThread.updatedAt
        } else {
            let createdThread = LocalAskNoteThread(
                id: legacyThreadID,
                userBookID: userBookID,
                title: cleanTitle,
                createdAt: legacyMessages.first?.createdAt ?? timestamp,
                updatedAt: updatedAt
            )
            modelContext.insert(createdThread)
            threadUpdatedAt = createdThread.updatedAt
        }
        try enqueueRecordUpsert(
            entityType: .askNoteThread,
            recordID: legacyThreadID,
            timestamp: threadUpdatedAt
        )

        try adoptLegacyMessages(legacyMessages, intoThreadID: legacyThreadID, updatedAt: updatedAt)
        try saveContext()
        return legacyThreadID
    }

    private func fetchLegacyUnthreadedMessages(forBookID userBookID: String) throws(APIError) -> [LocalAskNoteMessage] {
        try fetchAskNoteMessages(forBookID: userBookID)
            .filter { $0.threadID == nil && $0.deletedAt == nil }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id < rhs.id
            }
    }

    private func adoptLegacyMessages(
        _ messages: [LocalAskNoteMessage],
        intoThreadID threadID: String,
        updatedAt: Date
    ) throws(APIError) {
        for message in messages {
            message.threadID = threadID
            message.updatedAt = max(message.updatedAt, updatedAt)
            try enqueueRecordUpsert(
                entityType: .askNoteMessage,
                recordID: message.id,
                timestamp: message.updatedAt
            )
        }
    }

    public func deleteAskBookNotesThreadLocally(userBookID: String, threadID: String?) throws(APIError) {
        let timestamp = now()
        if let threadID {
            let messagesToDelete = try fetchAskNoteMessages(forBookID: userBookID)
                .filter { $0.threadID == threadID && $0.deletedAt == nil }
            if let thread = try fetchAskNoteThread(id: threadID) {
                let isRemotePlaceholder = thread.userBookID.isEmpty && thread.deletedAt != nil
                guard thread.userBookID == userBookID || isRemotePlaceholder else {
                    throw .notFound("Chat not found locally.")
                }
                if isRemotePlaceholder, !messagesToDelete.isEmpty {
                    thread.userBookID = userBookID
                }
                if thread.deletedAt == nil {
                    try softDeleteAndEnqueueRecord(
                        thread,
                        entityType: .askNoteThread,
                        recordID: thread.id,
                        timestamp: timestamp
                    )
                }
            }
            for message in messagesToDelete {
                try softDeleteAndEnqueueRecord(
                    message,
                    entityType: .askNoteMessage,
                    recordID: message.id,
                    timestamp: timestamp
                )
            }
        } else {
            for message in try fetchAskNoteMessages(forBookID: userBookID)
            where message.threadID == nil && message.deletedAt == nil {
                try softDeleteAndEnqueueRecord(
                    message,
                    entityType: .askNoteMessage,
                    recordID: message.id,
                    timestamp: timestamp
                )
            }
        }
        try saveContext()
    }

    private func upsertThreadForExchange(
        threadID: String,
        userBookID: String,
        initialThreadTitle: String?,
        question: String,
        questionCreatedAt: Date,
        adoptedMessages: [LocalAskNoteMessage],
        updatedAt: Date
    ) throws(APIError) -> LocalAskNoteThread {
        if let existing = try fetchAskNoteThread(id: threadID) {
            let isRemotePlaceholder = existing.userBookID.isEmpty && existing.deletedAt != nil
            guard existing.userBookID == userBookID || isRemotePlaceholder else {
                throw .notFound("Chat not found locally.")
            }
            if isRemotePlaceholder {
                existing.userBookID = userBookID
                existing.createdAt = min(existing.createdAt, questionCreatedAt)
            }
            existing.deletedAt = nil
            existing.updatedAt = max(existing.updatedAt, updatedAt)
            if existing.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.title = resolvedNewThreadTitle(
                    initialThreadTitle: initialThreadTitle,
                    adoptedMessages: adoptedMessages,
                    question: question
                )
            }
            return existing
        }

        let title = resolvedNewThreadTitle(
            initialThreadTitle: initialThreadTitle,
            adoptedMessages: adoptedMessages,
            question: question
        )
        let createdAt = adoptedMessages.first?.createdAt ?? questionCreatedAt
        let created = LocalAskNoteThread(
            id: threadID,
            userBookID: userBookID,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
        modelContext.insert(created)
        return created
    }

    private func resolvedNewThreadTitle(
        initialThreadTitle: String?,
        adoptedMessages: [LocalAskNoteMessage],
        question: String
    ) -> String {
        if let initialThreadTitle, case let .success(valid) = AskMyNotesThreadTitle.validate(initialThreadTitle) {
            return valid
        }
        if let firstLegacyQuestion = adoptedMessages.first(where: { $0.role == .user })?.text {
            let derived = AskMyNotesThreadTitle.defaultTitle(from: firstLegacyQuestion)
            if derived != AskMyNotesThreadTitle.fallbackTitle {
                return derived
            }
        }
        return AskMyNotesThreadTitle.defaultTitle(from: question)
    }

    private func softDeleteAndEnqueueRecord<T: SyncableRecordModel>(
        _ record: T?,
        entityType: EncryptedRecordType,
        recordID: String,
        timestamp: Date
    ) throws(APIError) {
        let outboxType = entityType.outboxEntityType
        let key = entityKey(outboxType, id: recordID)
        let synced =
            (record?.recordVersion ?? 0) > 0
            || (record?.syncSeq ?? 0) > 0
            || inFlightOutboxEntityKeys.contains(key)

        if let record, record.deletedAt == nil {
            record.deletedAt = timestamp
            record.updatedAt = timestamp
        }

        try prunePendingOutbox(entityType: outboxType, entityID: recordID)
        if synced {
            try enqueueOutbox(
                entityType: outboxType,
                entityID: recordID,
                operation: .deleteRecord(entityType: entityType, recordID: recordID),
                timestamp: timestamp
            )
        }
    }

    private func collectMediaDeletion(
        blobID: String?,
        entityKey key: String,
        localPath: inout String?,
        timestamp: Date,
        filesToRemove: inout [String]
    ) throws(APIError) {
        if let blobID, !blobID.isEmpty {
            let blobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: blobID))
            try scheduleBlobDeletion(blobID: blobID, timestamp: timestamp)
            if !blobInFlight, let path = localPath, !path.isEmpty {
                filesToRemove.append(path)
                localPath = nil
            }
        } else if !inFlightOutboxEntityKeys.contains(key), let path = localPath, !path.isEmpty {
            filesToRemove.append(path)
            localPath = nil
        }
    }

    @discardableResult
    public func saveGeneratedReflectionLocally(
        userBookID: String,
        result: StatelessReflectionResult,
        sourceNoteFingerprints: [String: String] = [:],
        usesStructuredThemes: Bool? = nil
    ) throws(APIError) -> String {
        let timestamp = now()
        let existingReflections = try fetchReflections(forBookID: userBookID).filter { $0.deletedAt == nil }
        let nextVersion = (existingReflections.map(\.version).max() ?? 0) + 1
        let resolvedUsesStructuredThemes =
            usesStructuredThemes ?? (!result.themes.isEmpty || !sourceNoteFingerprints.isEmpty)
        let tombstoned = try tombstonedNoteIDs(forBookID: userBookID)
        let filteredThemes =
            resolvedUsesStructuredThemes
            ? filterThemes(result.themes, tombstonedNoteIDs: tombstoned)
            : result.themes
        let isStale: Bool
        if resolvedUsesStructuredThemes {
            let themesReferenceTombstoned = result.themes.contains { theme in
                theme.sourceNoteIDs.contains { tombstoned.contains($0) }
            }
            if sourceNoteFingerprints.isEmpty {
                isStale = themesReferenceTombstoned
            } else {
                let activeNotes = try fetchNotes(forBookID: userBookID).filter { $0.deletedAt == nil }
                var currentFingerprints: [String: String] = [:]
                var activeNoteIDs: Set<String> = []
                for note in activeNotes {
                    activeNoteIDs.insert(note.id)
                    let trimmed = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        currentFingerprints[note.id] = ReflectionThemeDiff.noteFingerprint(for: trimmed)
                    }
                }
                let hasDeletedSource = sourceNoteFingerprints.keys.contains { tombstoned.contains($0) }
                let hasEmptiedSource = activeNoteIDs.contains { noteID in
                    sourceNoteFingerprints[noteID] != nil && currentFingerprints[noteID] == nil
                }
                let hasEditedOrAddedNote = currentFingerprints.contains { noteID, fingerprint in
                    sourceNoteFingerprints[noteID] != fingerprint
                }
                isStale = themesReferenceTombstoned || hasDeletedSource || hasEmptiedSource || hasEditedOrAddedNote
            }
        } else {
            isStale = false
        }

        let reflectionID = UUIDv7.generate(now: timestamp)
        let reflection = LocalReflection(
            id: reflectionID,
            userBookID: userBookID,
            version: nextVersion,
            status: .ready,
            whatStayed: result.whatStayed,
            whereStuck: result.whereStuck,
            ahaMoments: result.ahaMoments,
            personalConnections: result.personalConnections,
            summaryShort: result.summaryShort,
            usesStructuredThemes: resolvedUsesStructuredThemes,
            themes: filteredThemes,
            personalConnectionsAnswerID: result.personalConnectionsAnswerID,
            sourceNoteFingerprints: sourceNoteFingerprints,
            generatedAt: timestamp,
            stale: isStale,
            updatedAt: timestamp
        )
        modelContext.insert(reflection)
        try enqueueRecordUpsert(entityType: .reflection, recordID: reflectionID, timestamp: timestamp)

        // Preserve completed, user-edited, and confirmed actions while replacing stale unconfirmed AI suggestions.
        let existingActions = try fetchActions(forBookID: userBookID).filter { $0.deletedAt == nil }
        var preservedTexts: Set<String> = []
        var maxSortOrder = -1

        for action in existingActions {
            if action.isCompleted || action.isUserEdited || action.confirmationState == .confirmed {
                preservedTexts.insert(action.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                maxSortOrder = max(maxSortOrder, action.sortOrder)
                continue
            }
            try softDeleteAndEnqueueRecord(
                action,
                entityType: .action,
                recordID: action.id,
                timestamp: timestamp
            )
        }

        var nextSortOrder = maxSortOrder + 1
        for rawText in result.suggestedActions {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = trimmed.lowercased()
            guard preservedTexts.insert(normalized).inserted else { continue }

            let actionID = UUIDv7.generate(now: timestamp)
            let action = LocalReflectionAction(
                id: actionID,
                userBookID: userBookID,
                reflectionID: reflectionID,
                text: trimmed,
                isCompleted: false,
                isUserEdited: false,
                confirmationState: .needsReview,
                sortOrder: nextSortOrder,
                updatedAt: timestamp
            )
            modelContext.insert(action)
            try enqueueRecordUpsert(entityType: .action, recordID: actionID, timestamp: timestamp)
            nextSortOrder += 1
        }

        try saveContext()
        return reflectionID
    }

    @discardableResult
    public func saveReflectAnswerLocally(_ mutation: SaveReflectAnswerMutation) throws(APIError) -> String {
        let timestamp = now()
        let answer = LocalReflectAnswer(
            id: mutation.id,
            userBookID: mutation.userBookID,
            question: mutation.question,
            answer: mutation.answer,
            relatedNoteIDs: mutation.relatedNoteIDs,
            answeredAt: mutation.answeredAt,
            updatedAt: timestamp
        )
        modelContext.insert(answer)
        try enqueueRecordUpsert(entityType: .reflectAnswer, recordID: mutation.id, timestamp: timestamp)
        try saveContext()
        return mutation.id
    }

    public func deleteReflectAnswerLocally(answerID: String) throws(APIError) {
        let timestamp = now()
        let existingAnswer = try fetchReflectAnswer(id: answerID)
        try softDeleteAndEnqueueRecord(
            existingAnswer,
            entityType: .reflectAnswer,
            recordID: answerID,
            timestamp: timestamp
        )
        try saveContext()
    }

    @discardableResult
    public func saveGeneratedInsightLocally(
        period: InsightsPeriodValue,
        keyInsight: String
    ) throws(APIError) -> String {
        let timestamp = now()
        let snapshot: LocalInsightSnapshot
        if let existing = try fetchActiveInsightSnapshot(period: period) {
            snapshot = existing
        } else {
            let created = LocalInsightSnapshot(
                id: UUIDv7.generate(now: timestamp),
                period: period,
                status: .ready
            )
            modelContext.insert(created)
            snapshot = created
        }

        snapshot.period = period
        snapshot.status = .ready
        snapshot.keyInsight = keyInsight
        snapshot.generatedAt = timestamp
        snapshot.updatedAt = timestamp
        snapshot.deletedAt = nil

        try enqueueRecordUpsert(entityType: .insightSnapshot, recordID: snapshot.id, timestamp: timestamp)
        try saveContext()
        return snapshot.id
    }

    public func seedInitialProfileIfNeeded(userID: String, displayName: String?) throws(APIError) {
        let trimmedUserID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUserID.isEmpty else { return }

        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let timestamp = now()

        let existing = try fetchLibraryProfile(for: trimmedUserID)
        if let existing {
            if !trimmedName.isEmpty && existing.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.displayName = trimmedName
                existing.updatedAt = existing.recordVersion == 0 && existing.syncSeq == 0 ? .distantPast : timestamp
                try enqueueRecordUpsert(entityType: .profile, recordID: trimmedUserID, timestamp: timestamp)
                try saveContext()
            }
            return
        }

        // Keep initial Apple-seeded profiles at .distantPast so an existing server profile wins LWW on re-authorization.
        let created = LocalReaderProfile(
            id: trimmedUserID,
            displayName: trimmedName,
            updatedAt: .distantPast
        )
        modelContext.insert(created)
        if !trimmedName.isEmpty {
            try enqueueRecordUpsert(entityType: .profile, recordID: trimmedUserID, timestamp: timestamp)
        }
        try saveContext()
    }

    public func updateProfileLocally(
        _ mutation: UpdateMeMutation,
        userID: String? = nil,
        fallbackProfile: ReaderProfile? = nil
    ) throws(APIError) {
        let timestamp = now()
        let existingProfileID = try fetchLibraryProfile()?.id
        let resolvedUserID = userID ?? fallbackProfile?.id ?? existingProfileID ?? "me"
        let profile = try resolveOrInsertProfile(userID: resolvedUserID, fallbackProfile: fallbackProfile)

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

        try enqueueRecordUpsert(entityType: .profile, recordID: profile.id, timestamp: timestamp)
        try saveContext()
    }

    public func enqueueAvatarUploadLocally(
        userID: String,
        localFilePath: String,
        fallbackProfile: ReaderProfile? = nil
    ) throws(APIError) {
        let timestamp = now()
        let profile = try resolveOrInsertProfile(userID: userID, fallbackProfile: fallbackProfile)
        if let oldBlobID = profile.avatarBlobID, !oldBlobID.isEmpty {
            try scheduleBlobDeletion(blobID: oldBlobID, timestamp: timestamp)
        }
        let blobID = UUIDv7.generate(now: timestamp)
        profile.avatarBlobID = blobID
        profile.avatarLocalPath = localFilePath
        profile.updatedAt = timestamp

        try enqueueOutbox(
            entityType: .blob,
            entityID: blobID,
            operation: .uploadEncryptedBlob(
                EncryptedBlobUploadPayload(
                    blobID: blobID,
                    targetEntityType: .profile,
                    targetEntityID: profile.id,
                    localFilePath: localFilePath
                )
            ),
            timestamp: timestamp
        )
        try enqueueRecordUpsert(entityType: .profile, recordID: profile.id, timestamp: timestamp)
        try saveContext()
    }

    public func setProfileAvatarLocalPath(userID: String, localPath: String) throws(APIError) {
        guard let profile = try fetchLibraryProfile(for: userID) else {
            throw .notFound("Reader profile not found locally.")
        }
        profile.avatarLocalPath = localPath
        try saveContext()
    }

    @discardableResult
    public func applyAccountMetadata(
        _ profile: ReaderProfile,
        expectedGeneration: UInt64? = nil
    ) throws(APIError) -> Bool {
        if let expectedGeneration {
            try ensureActiveGeneration(expectedGeneration)
        }
        guard try upsertAccountMetadata(profile) else { return false }
        try saveContext()
        return true
    }

    public func enqueueInitialEncryptedMigration(userID: String) throws(APIError) {
        let trimmedUserID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUserID.isEmpty else { return }

        let profile = try fetchLibraryProfile()
        // Only the explicit pre-encryption migration can replace the legacy placeholder.
        if let profile, profile.id != trimmedUserID && profile.id != "me" {
            throw .failedPrecondition("The saved library belongs to another account.")
        }
        let timestamp = now()
        let syncState = try fetchOrCreateSyncState()
        syncState.cursor = 0

        // Drop undecodable legacy outbox rows left over from pre-E2EE builds before re-queueing current models.
        let existingOutbox: [LocalOutboxEntry]
        do {
            existingOutbox = try modelContext.fetch(FetchDescriptor<LocalOutboxEntry>())
        } catch {
            throw .localStorageFailed("Could not inspect existing outbox queue.")
        }
        for entry in existingOutbox where !inFlightOutboxEntryIDs.contains(entry.id) {
            if (try? JSONDecoder().decode(OutboxOperation.self, from: entry.operationData)) == nil {
                modelContext.delete(entry)
            }
        }

        let fileManager = FileManager.default
        let books = try fetchAllBooks()
        for book in books where book.deletedAt == nil && book.recordVersion == 0 {
            if let localCover = book.customCoverLocalPath,
                !localCover.isEmpty,
                fileManager.fileExists(atPath: localCover),
                book.customCoverBlobID == nil
            {
                let blobID = UUIDv7.generate(now: timestamp)
                book.customCoverBlobID = blobID
                try enqueueOutbox(
                    entityType: .blob,
                    entityID: blobID,
                    operation: .uploadEncryptedBlob(
                        EncryptedBlobUploadPayload(
                            blobID: blobID,
                            targetEntityType: .book,
                            targetEntityID: book.id,
                            localFilePath: localCover
                        )
                    ),
                    timestamp: timestamp
                )
            }
            try enqueueRecordUpsert(entityType: .book, recordID: book.id, timestamp: timestamp)
        }

        for note in try fetchAllNotes() where note.deletedAt == nil && note.recordVersion == 0 {
            if let localAudio = note.localAudioPath,
                !localAudio.isEmpty,
                fileManager.fileExists(atPath: localAudio),
                note.audioBlobID == nil
            {
                let blobID = UUIDv7.generate(now: timestamp)
                note.audioBlobID = blobID
                try enqueueOutbox(
                    entityType: .blob,
                    entityID: blobID,
                    operation: .uploadEncryptedBlob(
                        EncryptedBlobUploadPayload(
                            blobID: blobID,
                            targetEntityType: .note,
                            targetEntityID: note.id,
                            localFilePath: localAudio
                        )
                    ),
                    timestamp: timestamp
                )
            }
            try enqueueRecordUpsert(entityType: .note, recordID: note.id, timestamp: timestamp)
        }

        for reflection in try fetchAllReflections() where reflection.deletedAt == nil && reflection.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .reflection, recordID: reflection.id, timestamp: timestamp)
        }

        for action in try fetchAllActions() where action.deletedAt == nil && action.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .action, recordID: action.id, timestamp: timestamp)
        }

        for answer in try fetchAllReflectAnswers() where answer.deletedAt == nil && answer.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .reflectAnswer, recordID: answer.id, timestamp: timestamp)
        }

        for quote in try fetchAllQuotes() where quote.deletedAt == nil && quote.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .quote, recordID: quote.id, timestamp: timestamp)
        }

        for askThread in try fetchAllAskNoteThreads()
        where askThread.deletedAt == nil && askThread.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .askNoteThread, recordID: askThread.id, timestamp: timestamp)
        }

        for askMessage in try fetchAllAskNoteMessages()
        where askMessage.deletedAt == nil && askMessage.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .askNoteMessage, recordID: askMessage.id, timestamp: timestamp)
        }

        for snapshot in try fetchAllInsightSnapshots() where snapshot.deletedAt == nil && snapshot.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .insightSnapshot, recordID: snapshot.id, timestamp: timestamp)
        }

        for skill in try fetchAllSkills() where skill.deletedAt == nil && skill.recordVersion == 0 {
            try enqueueRecordUpsert(entityType: .skill, recordID: skill.id, timestamp: timestamp)
        }

        if let profile {
            if profile.id != trimmedUserID {
                profile.id = trimmedUserID
            }
            if profile.recordVersion == 0 {
                let hasIdentity =
                    !profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || profile.roleHeadline != nil
                    || profile.bio != nil
                    || !profile.focusSkillNames.isEmpty
                    || profile.avatarBlobID != nil
                    || profile.avatarLocalPath != nil
                if hasIdentity {
                    if let localAvatar = profile.avatarLocalPath,
                        !localAvatar.isEmpty,
                        fileManager.fileExists(atPath: localAvatar),
                        profile.avatarBlobID == nil
                    {
                        let blobID = UUIDv7.generate(now: timestamp)
                        profile.avatarBlobID = blobID
                        try enqueueOutbox(
                            entityType: .blob,
                            entityID: blobID,
                            operation: .uploadEncryptedBlob(
                                EncryptedBlobUploadPayload(
                                    blobID: blobID,
                                    targetEntityType: .profile,
                                    targetEntityID: trimmedUserID,
                                    localFilePath: localAvatar
                                )
                            ),
                            timestamp: timestamp
                        )
                    }
                    try enqueueRecordUpsert(entityType: .profile, recordID: trimmedUserID, timestamp: timestamp)
                }
            }
        }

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
        if let profile = try fetchLibraryProfile() {
            profile.voiceMinutesUsed = result.quota.voiceMinutesUsed
            profile.voiceMinutesLimit = result.quota.voiceMinutesLimit
            profile.reflectionsUsed = result.quota.reflectionsUsed
            profile.reflectionsLimit = result.quota.reflectionsLimit
            profile.insightsUsed = result.quota.insightsUsed
            profile.insightsLimit = result.quota.insightsLimit
            profile.periodResetsAt = result.quota.periodResetsAt
        }
        try saveContext()
    }

    public func syncNow(ignoreBackoff: Bool = false) async throws(APIError) -> SyncReport {
        let initialDataGeneration = dataGeneration
        let initialCancelGeneration = cancelGeneration
        while let existing = inFlightSync {
            do {
                let report = try await awaitSyncTask(existing.task)
                if !ignoreBackoff {
                    return report
                }
                if existing.ignoreBackoff && mutationVersion == existing.startMutationVersion {
                    return report
                }
            } catch .cancelled {
                if Task.isCancelled
                    || dataGeneration != initialDataGeneration
                    || cancelGeneration != initialCancelGeneration
                {
                    throw .cancelled
                }
            } catch {
                if !ignoreBackoff || existing.ignoreBackoff {
                    throw error
                }
            }
            if inFlightSync?.token == existing.token {
                break
            }
        }

        let generation = dataGeneration
        let startMutationVersion = mutationVersion
        inFlightSyncToken &+= 1
        let token = inFlightSyncToken
        let task = Task<SyncReport, Error> {
            defer { self.clearInFlightSyncIfMatching(token: token) }
            return try await self.runSyncPass(ignoreBackoff: ignoreBackoff, generation: generation)
        }
        inFlightSync = InFlightSync(
            token: token,
            ignoreBackoff: ignoreBackoff,
            startMutationVersion: startMutationVersion,
            task: task
        )

        return try await awaitSyncTask(task)
    }

    public func currentCursor() throws(APIError) -> Int64 {
        try fetchSyncState()?.cursor ?? 0
    }

    public func pendingOutboxCount() throws(APIError) -> Int {
        let pendingRaw = OutboxStatus.pending.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw }
        )
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw .localStorageFailed("Could not count pending outbox items.")
        }
    }

    public func cancelLibrarySync() {
        cancelGeneration &+= 1
        inFlightSync?.task.cancel()
    }

    public func wipeAllLocalData() throws(APIError) {
        dataGeneration &+= 1
        latestAccountUpdate = .distantPast
        cancelLibrarySync()
        inFlightSync = nil

        do {
            let audioPaths = try modelContext.fetch(FetchDescriptor<LocalNote>()).compactMap(\.localAudioPath)
            let coverPaths = try modelContext.fetch(FetchDescriptor<LocalBook>()).compactMap(\.customCoverLocalPath)
            let avatarPaths = try modelContext.fetch(FetchDescriptor<LocalReaderProfile>()).compactMap(
                \.avatarLocalPath)

            try modelContext.delete(model: LocalBook.self)
            try modelContext.delete(model: LocalSkill.self)
            try modelContext.delete(model: LocalNote.self)
            try modelContext.delete(model: LocalQuote.self)
            try modelContext.delete(model: LocalAskNoteThread.self)
            try modelContext.delete(model: LocalAskNoteMessage.self)
            try modelContext.delete(model: LocalReflection.self)
            try modelContext.delete(model: LocalReflectionAction.self)
            try modelContext.delete(model: LocalReflectAnswer.self)
            try modelContext.delete(model: LocalInsightSnapshot.self)
            try modelContext.delete(model: LocalEntitlement.self)
            try modelContext.delete(model: LocalReaderProfile.self)
            try modelContext.delete(model: LocalOutboxEntry.self)
            try modelContext.delete(model: LocalSyncState.self)
            try modelContext.save()

            let fileManager = FileManager.default
            for path in Set(audioPaths + coverPaths + avatarPaths) where !path.isEmpty {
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

        // Keep local mutations queued safely whenever the E2EE vault is locked or not yet configured.
        guard let credentials = await vaultCredentialsProvider(),
            credentials.masterKey.count == VaultCrypto.masterKeyByteCount,
            !credentials.userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return SyncReport(
                flushedCount: 0,
                pulledPages: 0,
                finalCursor: try currentCursor(),
                pendingOutboxCount: try pendingOutboxCount(),
                syncedProfile: nil,
                skippedBecauseVaultLocked: true
            )
        }
        try ensureActiveGeneration(generation)

        _ = try fetchLibraryProfile(for: credentials.userID)
        let localEntitlement = try fetchEntitlement()
        let knownNonPro = localEntitlement.map { !$0.isActivePro(at: now()) } ?? false

        var flushedCount = 0
        var pausedForPro = false

        if !knownNonPro {
            let flushResult = try await flushOutbox(
                apiClient: apiClient,
                mediaClient: mediaClient,
                credentials: credentials,
                ignoreBackoff: ignoreBackoff,
                generation: generation
            )
            flushedCount = flushResult.flushedCount
            pausedForPro = flushResult.pausedForPro
            try ensureActiveGeneration(generation)
        }

        let (pulledPages, finalCursor, syncedProfile) = try await pullRecords(
            apiClient: apiClient,
            credentials: credentials,
            generation: generation
        )
        try ensureActiveGeneration(generation)

        // If a downgraded client pulled a renewed Pro entitlement, immediately flush queued local edits.
        if knownNonPro {
            let renewedPro = try fetchEntitlement()?.isActivePro(at: now()) ?? false
            if renewedPro, try pendingOutboxCount() > 0 {
                let flushResult = try await flushOutbox(
                    apiClient: apiClient,
                    mediaClient: mediaClient,
                    credentials: credentials,
                    ignoreBackoff: ignoreBackoff,
                    generation: generation
                )
                flushedCount = flushResult.flushedCount
                pausedForPro = flushResult.pausedForPro
                try ensureActiveGeneration(generation)
            } else {
                pausedForPro = (try pendingOutboxCount()) > 0
            }
        }

        return SyncReport(
            flushedCount: flushedCount,
            pulledPages: pulledPages,
            finalCursor: finalCursor,
            pendingOutboxCount: try pendingOutboxCount(),
            syncedProfile: syncedProfile.flatMap { $0.updatedAt >= latestAccountUpdate ? $0 : nil },
            skippedBecauseVaultLocked: false,
            pausedBecauseProRequired: pausedForPro
        )
    }

    private func resolveOrInsertProfile(
        userID: String,
        fallbackProfile: ReaderProfile?
    ) throws(APIError) -> LocalReaderProfile {
        if let existing = try fetchLibraryProfile(for: userID) {
            return existing
        }

        let inserted = LocalReaderProfile(
            id: userID,
            displayName: "",
            aiConsentAt: fallbackProfile?.aiConsentAt,
            voiceMinutesUsed: fallbackProfile?.quota.voiceMinutesUsed ?? 0,
            voiceMinutesLimit: fallbackProfile?.quota.voiceMinutesLimit ?? 5,
            reflectionsUsed: fallbackProfile?.quota.reflectionsUsed ?? 0,
            reflectionsLimit: fallbackProfile?.quota.reflectionsLimit ?? 2,
            insightsUsed: fallbackProfile?.quota.insightsUsed ?? 0,
            insightsLimit: fallbackProfile?.quota.insightsLimit ?? 2,
            periodResetsAt: fallbackProfile?.quota.periodResetsAt ?? .distantFuture
        )
        modelContext.insert(inserted)
        return inserted
    }

    private func clearInFlightSyncIfMatching(token: UInt64) {
        if inFlightSync?.token == token {
            inFlightSync = nil
        }
    }

    private func awaitSyncTask(_ task: Task<SyncReport, Error>) async throws(APIError) -> SyncReport {
        if Task.isCancelled {
            throw .cancelled
        }

        let state = Mutex<SyncWaiterState>(.idle)
        let driver = Task {
            let result: Result<SyncReport, Error>
            do {
                result = .success(try await task.value)
            } catch {
                result = .failure(error)
            }
            let continuation: CheckedContinuation<SyncReport, Error>? = state.withLock { current in
                switch current {
                case let .waiting(cont):
                    current = .completed(result)
                    return cont
                case .idle:
                    current = .completed(result)
                    return nil
                case .completed, .cancelled:
                    return nil
                }
            }
            continuation?.resume(with: result)
        }
        defer { driver.cancel() }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let immediate: Result<SyncReport, Error>? = state.withLock { current in
                        switch current {
                        case let .completed(result):
                            return result
                        case .cancelled:
                            return .failure(CancellationError())
                        case .idle, .waiting:
                            current = .waiting(continuation)
                            return nil
                        }
                    }
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            } onCancel: {
                let continuation: CheckedContinuation<SyncReport, Error>? = state.withLock { current in
                    switch current {
                    case let .waiting(cont):
                        current = .cancelled
                        return cont
                    case .idle:
                        current = .cancelled
                        return nil
                    case .completed, .cancelled:
                        return nil
                    }
                }
                continuation?.resume(throwing: CancellationError())
            }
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
