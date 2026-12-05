import Foundation
import SwiftData

extension SyncEngine {
    func enqueueOutbox(
        entityType: OutboxEntityType,
        entityID: String,
        operation: OutboxOperation,
        timestamp: Date,
        nextRetryAt: Date? = nil
    ) throws(APIError) {
        let syncState = try fetchOrCreateSyncState()
        let sequence = syncState.nextOutboxSequence
        syncState.nextOutboxSequence += 1

        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(operation)
        } catch {
            throw .localStorageFailed("Could not encode outbox mutation.")
        }

        let entry = LocalOutboxEntry(
            id: UUIDv7.generate(now: timestamp),
            sequenceOrder: sequence,
            idempotencyKey: UUIDv7.generate(now: timestamp),
            entityType: entityType,
            entityID: entityID,
            operationData: encoded,
            status: .pending,
            attemptCount: 0,
            nextRetryAt: nextRetryAt,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        modelContext.insert(entry)
    }

    func pendingVoiceUploadEntry(noteID: String) throws(APIError) -> (LocalOutboxEntry, VoiceNoteUploadMutation)? {
        let typeRaw = OutboxEntityType.note.rawValue
        let targetID = noteID
        let pendingRaw = OutboxStatus.pending.rawValue
        let awaitingRaw = OutboxStatus.awaitingConsent.rawValue
        let failedRaw = OutboxStatus.failedPermanent.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate {
                $0.entityTypeRaw == typeRaw
                    && $0.entityID == targetID
                    && ($0.statusRaw == pendingRaw || $0.statusRaw == awaitingRaw || $0.statusRaw == failedRaw)
            },
            sortBy: [SortDescriptor(\LocalOutboxEntry.sequenceOrder, order: .forward)]
        )
        let entries: [LocalOutboxEntry]
        do {
            entries = try modelContext.fetch(descriptor)
        } catch {
            throw .localStorageFailed("Could not inspect pending voice note uploads.")
        }
        for entry in entries where entry.id != inFlightOutboxEntryID {
            if let op = try? JSONDecoder().decode(OutboxOperation.self, from: entry.operationData),
               case let .uploadVoiceNote(payload) = op {
                return (entry, payload)
            }
        }
        return nil
    }

    func flushOutbox(
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        ignoreBackoff: Bool,
        generation: UInt64
    ) async throws(APIError) -> Int {
        let pendingRaw = OutboxStatus.pending.rawValue
        let awaitingRaw = OutboxStatus.awaitingConsent.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw || $0.statusRaw == awaitingRaw },
            sortBy: [SortDescriptor(\LocalOutboxEntry.sequenceOrder, order: .forward)]
        )

        var flushedCount = 0
        var blockedEntityKeys: Set<String> = []
        let currentNow = now()

        // Drain newly queued mutations (including edits or deletes added while an RPC was in flight) before pulling deltas.
        while true {
            let entries: [LocalOutboxEntry]
            do {
                entries = try modelContext.fetch(descriptor)
            } catch {
                throw .localStorageFailed("Could not load outbox queue.")
            }

            var passFlushedCount = 0
            for entry in entries {
                try ensureActiveGeneration(generation)

                let operation: OutboxOperation
                do {
                    operation = try JSONDecoder().decode(OutboxOperation.self, from: entry.operationData)
                } catch {
                    entry.status = .failedPermanent
                    entry.lastError = "Corrupted outbox payload."
                    entry.updatedAt = now()
                    try saveContext()
                    continue
                }

                let entryKey = entityKey(for: entry)
                let dependencyKeys = parentEntityKeys(for: operation)

                if entry.status == .awaitingConsent && !ignoreBackoff {
                    blockedEntityKeys.insert(entryKey)
                    continue
                }
                if !ignoreBackoff, let nextRetryAt = entry.nextRetryAt, nextRetryAt > currentNow {
                    blockedEntityKeys.insert(entryKey)
                    continue
                }
                if blockedEntityKeys.contains(entryKey) || dependencyKeys.contains(where: blockedEntityKeys.contains) {
                    blockedEntityKeys.insert(entryKey)
                    continue
                }

                inFlightOutboxEntryID = entry.id
                inFlightOutboxEntityKey = entryKey
                defer {
                    inFlightOutboxEntryID = nil
                    inFlightOutboxEntityKey = nil
                }

                do {
                    try await executeOutboxEntry(
                        entry,
                        operation: operation,
                        apiClient: apiClient,
                        mediaClient: mediaClient,
                        generation: generation
                    )
                    try ensureActiveGeneration(generation)
                    modelContext.delete(entry)
                    try saveContext()
                    flushedCount += 1
                    passFlushedCount += 1
                } catch .unauthenticated {
                    throw .unauthenticated
                } catch .cancelled {
                    throw .cancelled
                } catch .consentRequired {
                    try ensureActiveGeneration(generation)
                    entry.status = .awaitingConsent
                    entry.lastError = APIError.consentRequired.localizedDescription
                    entry.updatedAt = now()
                    try saveContext()
                    blockedEntityKeys.insert(entryKey)
                } catch let error where error.isRetryable {
                    try ensureActiveGeneration(generation)
                    entry.attemptCount += 1
                    entry.lastError = error.localizedDescription
                    let backoffSeconds = min(300.0, pow(2.0, Double(min(entry.attemptCount, 8))))
                    entry.nextRetryAt = now().addingTimeInterval(backoffSeconds)
                    entry.updatedAt = now()
                    try saveContext()
                    blockedEntityKeys.insert(entryKey)
                } catch let error {
                    try ensureActiveGeneration(generation)
                    if isBenignIdempotentError(error, for: operation) {
                        modelContext.delete(entry)
                        try saveContext()
                        flushedCount += 1
                        passFlushedCount += 1
                        continue
                    }
                    entry.status = .failedPermanent
                    entry.lastError = error.localizedDescription
                    entry.updatedAt = now()
                    try markVoiceNoteFailedIfApplicable(operation: operation, error: error)
                    try saveContext()
                    blockedEntityKeys.insert(entryKey)
                }
            }

            if passFlushedCount == 0 {
                break
            }
        }

        return flushedCount
    }

    private func executeOutboxEntry(
        _ entry: LocalOutboxEntry,
        operation: OutboxOperation,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        generation: UInt64
    ) async throws(APIError) {
        switch operation {
        case let .addBook(mutation):
            let book = try await apiClient.addBook(mutation, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteBook(book, pendingEntityKeys: pending, isOutboxResponse: true)

        case let .updateBook(mutation):
            let book = try await apiClient.updateBook(mutation, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteBook(book, pendingEntityKeys: pending, isOutboxResponse: true)

        case let .deleteBook(bookID):
            try await apiClient.deleteBook(id: bookID, idempotencyKey: entry.idempotencyKey)

        case var .uploadBookCover(payload):
            try await executeBookCoverUpload(
                entry: entry,
                payload: &payload,
                apiClient: apiClient,
                mediaClient: mediaClient,
                generation: generation
            )

        case let .createTextNote(mutation):
            let note = try await apiClient.createTextNote(mutation, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteNote(note, pendingEntityKeys: pending, isOutboxResponse: true)
            try recomputeBookNotesCount(bookID: note.userBookID)

        case var .uploadVoiceNote(payload):
            try await executeVoiceNoteUpload(
                entry: entry,
                payload: &payload,
                apiClient: apiClient,
                mediaClient: mediaClient,
                generation: generation
            )

        case let .enqueueVoiceTranscription(noteID):
            let transcribedNote = try await apiClient.enqueueNoteTranscription(
                noteID: noteID,
                idempotencyKey: entry.idempotencyKey
            )
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteNote(transcribedNote, pendingEntityKeys: pending, isOutboxResponse: true)
            try recomputeBookNotesCount(bookID: transcribedNote.userBookID)

        case let .updateNote(noteID, content):
            let note = try await apiClient.updateNote(id: noteID, content: content, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteNote(note, pendingEntityKeys: pending, isOutboxResponse: true)

        case let .deleteNote(noteID):
            try await apiClient.deleteNote(id: noteID, idempotencyKey: entry.idempotencyKey)

        case let .createBookAction(mutation):
            let action = try await apiClient.createBookAction(mutation, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteAction(action, pendingEntityKeys: pending, isOutboxResponse: true)

        case let .updateAction(mutation):
            let action = try await apiClient.updateAction(mutation, idempotencyKey: entry.idempotencyKey)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try applyRemoteAction(action, pendingEntityKeys: pending, isOutboxResponse: true)

        case let .deleteAction(actionID):
            try await apiClient.deleteAction(id: actionID, idempotencyKey: entry.idempotencyKey)

        case let .updateMe(mutation):
            let profile = try await apiClient.updateMe(mutation)
            try ensureActiveGeneration(generation)
            let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
            try upsertProfile(profile, pendingEntityKeys: pending, isOutboxResponse: true)
        }
    }

    private func executeBookCoverUpload(
        entry: LocalOutboxEntry,
        payload: inout BookCoverUploadMutation,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        generation: UInt64
    ) async throws(APIError) {
        if !payload.coverUploaded {
            let uploadInfo: SignedUploadInfo
            if let existing = payload.signedUpload, existing.expiresAt > now().addingTimeInterval(15) {
                uploadInfo = existing
            } else {
                let initKey = payload.signedURLRefreshCount == 0
                    ? entry.idempotencyKey
                    : UUIDv7.generate(now: now())
                let minted = try await apiClient.initBookCoverUpload(
                    userBookID: payload.userBookID,
                    contentType: payload.contentType,
                    sizeBytes: payload.sizeBytes,
                    idempotencyKey: initKey
                )
                try ensureActiveGeneration(generation)
                payload.signedUpload = minted
                try persistCoverPayload(payload, into: entry)
                try saveContext()
                uploadInfo = minted
            }

            let localURL = URL(fileURLWithPath: payload.localFilePath)
            do {
                try await mediaClient.uploadFile(from: localURL, to: uploadInfo)
            } catch .mediaTransferFailed(403) where payload.signedURLRefreshCount < 2 {
                // Signed GCS PUT URL may have expired mid-transfer; clear cached URL and re-mint up to twice.
                try ensureActiveGeneration(generation)
                payload.signedUpload = nil
                payload.signedURLRefreshCount += 1
                try persistCoverPayload(payload, into: entry)
                try saveContext()
                throw .unavailable("Book cover upload URL expired; retrying.")
            }

            try ensureActiveGeneration(generation)
            payload.coverUploaded = true
            try persistCoverPayload(payload, into: entry)
            try saveContext()
        }

        guard let objectKey = payload.signedUpload?.objectKey else {
            throw .invalidArgument("Missing uploaded book cover object key.")
        }

        let updatedBook = try await apiClient.updateBook(
            UpdateBookMutation(
                id: payload.userBookID,
                customCoverGCSKey: .set(objectKey)
            ),
            idempotencyKey: payload.updateBookIdempotencyKey
        )
        try ensureActiveGeneration(generation)
        let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
        try applyRemoteBook(updatedBook, pendingEntityKeys: pending, isOutboxResponse: true)
    }

    private func persistCoverPayload(
        _ payload: BookCoverUploadMutation,
        into entry: LocalOutboxEntry
    ) throws(APIError) {
        do {
            entry.operationData = try JSONEncoder().encode(OutboxOperation.uploadBookCover(payload))
            entry.updatedAt = now()
        } catch {
            throw .localStorageFailed("Could not update book cover upload progress in outbox.")
        }
    }

    private func executeVoiceNoteUpload(
        entry: LocalOutboxEntry,
        payload: inout VoiceNoteUploadMutation,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        generation: UInt64
    ) async throws(APIError) {
        if !payload.audioUploaded {
            let uploadInfo: SignedUploadInfo
            if let existing = payload.signedUpload, existing.expiresAt > now().addingTimeInterval(15) {
                uploadInfo = existing
            } else {
                let initResult = try await apiClient.initVoiceNote(payload, idempotencyKey: entry.idempotencyKey)
                try ensureActiveGeneration(generation)
                payload.signedUpload = initResult.upload
                try persistVoicePayload(payload, into: entry)
                var pending = try activePendingEntityKeys(excludingEntryID: entry.id)
                let hasLocalTranscript = !(payload.localTranscript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if hasLocalTranscript {
                    // Preserve the local transcript and ready status until the subsequent updateNote finishes.
                    pending.insert(entityKey(for: entry))
                }
                try applyRemoteNote(initResult.note, pendingEntityKeys: pending, isOutboxResponse: true)
                try saveContext()
                uploadInfo = initResult.upload
            }

            let localURL = URL(fileURLWithPath: payload.localAudioPath)
            do {
                try await mediaClient.uploadFile(from: localURL, to: uploadInfo)
            } catch .mediaTransferFailed(403) where payload.signedURLRefreshCount < 2 {
                // Signed GCS PUT URL may have expired mid-transfer; clear cached URL and retry via InitVoiceNote up to twice.
                try ensureActiveGeneration(generation)
                payload.signedUpload = nil
                payload.signedURLRefreshCount += 1
                try persistVoicePayload(payload, into: entry)
                try saveContext()
                throw .unavailable("Voice upload URL expired; retrying.")
            }

            try ensureActiveGeneration(generation)
            payload.audioUploaded = true
            try persistVoicePayload(payload, into: entry)
            try saveContext()
        }

        let trimmedTranscript = payload.localTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcribedNote: NoteDTO
        if !trimmedTranscript.isEmpty {
            transcribedNote = try await apiClient.updateNote(
                id: payload.id,
                content: trimmedTranscript,
                idempotencyKey: payload.transcribeIdempotencyKey
            )
        } else {
            transcribedNote = try await apiClient.enqueueNoteTranscription(
                noteID: payload.id,
                idempotencyKey: payload.transcribeIdempotencyKey
            )
        }
        try ensureActiveGeneration(generation)
        let pending = try activePendingEntityKeys(excludingEntryID: entry.id)
        try applyRemoteNote(transcribedNote, pendingEntityKeys: pending, isOutboxResponse: true)
        try recomputeBookNotesCount(bookID: transcribedNote.userBookID)
    }

    func persistVoicePayload(
        _ payload: VoiceNoteUploadMutation,
        into entry: LocalOutboxEntry
    ) throws(APIError) {
        do {
            entry.operationData = try JSONEncoder().encode(OutboxOperation.uploadVoiceNote(payload))
            entry.updatedAt = now()
        } catch {
            throw .localStorageFailed("Could not update voice upload progress in outbox.")
        }
    }

    private func parentEntityKeys(for operation: OutboxOperation) -> [String] {
        switch operation {
        case let .createTextNote(mutation):
            [entityKey(.book, id: mutation.userBookID)]
        case let .uploadVoiceNote(mutation):
            [entityKey(.book, id: mutation.userBookID)]
        case let .createBookAction(mutation):
            [entityKey(.book, id: mutation.userBookID)]
        case .addBook, .updateBook, .deleteBook, .uploadBookCover, .enqueueVoiceTranscription, .updateNote, .deleteNote, .updateAction, .deleteAction, .updateMe:
            []
        }
    }

    private func markVoiceNoteFailedIfApplicable(
        operation: OutboxOperation,
        error: APIError
    ) throws(APIError) {
        let targetNoteID: String? = switch operation {
        case let .uploadVoiceNote(payload):
            payload.id
        case let .enqueueVoiceTranscription(noteID):
            noteID
        default:
            nil
        }
        guard let targetNoteID, let note = try fetchNote(id: targetNoteID), note.deletedAt == nil else {
            return
        }
        note.transcriptionStatus = .failed
        note.transcriptionError = error.localizedDescription
        note.updatedAt = now()
    }

    private func isBenignIdempotentError(_ error: APIError, for operation: OutboxOperation) -> Bool {
        switch (error, operation) {
        case (.notFound, .deleteBook), (.notFound, .deleteNote), (.notFound, .deleteAction):
            true
        default:
            false
        }
    }

    func entityKey(for entry: LocalOutboxEntry) -> String {
        "\(entry.entityTypeRaw):\(entry.entityID)"
    }

    func entityKey(_ entityType: OutboxEntityType, id: String) -> String {
        "\(entityType.rawValue):\(id)"
    }
}
