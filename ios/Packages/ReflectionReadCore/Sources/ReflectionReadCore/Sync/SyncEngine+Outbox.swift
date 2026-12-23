import Foundation
import SwiftData

extension SyncEngine {
    private static let maxPushBatchSize = 100
    private static let maxPushBatchBytes = 3 * 1024 * 1024
    private static let maxConflictRetriesPerRecord = 3
    private static let minEncryptedBlobBytes: Int64 = 41
    private static let maxEncryptedBlobBytes: Int64 = 10 * 1024 * 1024

    func enqueueRecordUpsert(
        entityType: EncryptedRecordType,
        recordID: String,
        timestamp: Date
    ) throws(APIError) {
        let outboxType = entityType.outboxEntityType
        try prunePendingOutbox(entityType: outboxType, entityID: recordID)
        try enqueueOutbox(
            entityType: outboxType,
            entityID: recordID,
            operation: .upsertRecord(entityType: entityType, recordID: recordID),
            timestamp: timestamp
        )
    }

    func scheduleBlobDeletion(blobID: String, timestamp: Date) throws(APIError) {
        let trimmed = blobID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let blobKey = entityKey(.blob, id: trimmed)
        let isBlobInFlight = inFlightOutboxEntityKeys.contains(blobKey)
        let hadUnstartedUpload = try prunePendingBlobUploads(blobID: trimmed)
        if hadUnstartedUpload && !isBlobInFlight {
            return
        }

        try enqueueOutbox(
            entityType: .blob,
            entityID: trimmed,
            operation: .deleteBlob(blobID: trimmed),
            timestamp: timestamp
        )
    }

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
        mutationVersion &+= 1
    }

    func flushOutbox(
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        credentials: VaultSyncCredentials,
        ignoreBackoff: Bool,
        generation: UInt64
    ) async throws(APIError) -> (flushedCount: Int, pausedForPro: Bool) {
        let pendingRaw = OutboxStatus.pending.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw },
            sortBy: [SortDescriptor(\LocalOutboxEntry.sequenceOrder, order: .forward)]
        )

        var flushedCount = 0
        var blockedEntityKeys = try permanentlyBlockedBlobTargetKeys()
        var conflictRetries: [String: Int] = [:]
        let currentNow = now()

        while true {
            try ensureActiveGeneration(generation)
            let entries: [LocalOutboxEntry]
            do {
                entries = try modelContext.fetch(descriptor)
            } catch {
                throw .localStorageFailed("Could not load outbox queue.")
            }

            var blobEntries: [(LocalOutboxEntry, OutboxOperation)] = []
            var recordEntries: [(LocalOutboxEntry, OutboxOperation)] = []

            for entry in entries {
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
                if !ignoreBackoff, let nextRetryAt = entry.nextRetryAt, nextRetryAt > currentNow {
                    blockKeys(for: entry, operation: operation, into: &blockedEntityKeys)
                    continue
                }
                if blockedEntityKeys.contains(entryKey) {
                    blockKeys(for: entry, operation: operation, into: &blockedEntityKeys)
                    continue
                }

                switch operation {
                case .uploadEncryptedBlob, .deleteBlob:
                    blobEntries.append((entry, operation))
                case .upsertRecord, .deleteRecord:
                    recordEntries.append((entry, operation))
                }
            }

            var passProgress = 0

            for (entry, operation) in blobEntries {
                try ensureActiveGeneration(generation)
                let entryKey = entityKey(for: entry)
                if blockedEntityKeys.contains(entryKey) {
                    blockKeys(for: entry, operation: operation, into: &blockedEntityKeys)
                    continue
                }

                inFlightOutboxEntryIDs.insert(entry.id)
                inFlightOutboxEntityKeys.insert(entryKey)
                defer {
                    inFlightOutboxEntryIDs.remove(entry.id)
                    inFlightOutboxEntityKeys.remove(entryKey)
                }

                do {
                    try await executeBlobOutboxEntry(
                        entry,
                        operation: operation,
                        apiClient: apiClient,
                        mediaClient: mediaClient,
                        credentials: credentials,
                        generation: generation
                    )
                    try ensureActiveGeneration(generation)
                    if case let .uploadEncryptedBlob(payload) = operation {
                        try cleanupLocalMediaIfSupersededOrDeleted(for: payload)
                    }
                    modelContext.delete(entry)
                    try saveContext()
                    flushedCount += 1
                    passProgress += 1
                } catch .unauthenticated {
                    throw .unauthenticated
                } catch .cancelled {
                    throw .cancelled
                } catch .proRequired {
                    return (flushedCount, true)
                } catch let error where error.isRetryable {
                    try ensureActiveGeneration(generation)
                    markEntryRetryable(entry, error: error)
                    try saveContext()
                    blockKeys(for: entry, operation: operation, into: &blockedEntityKeys)
                } catch let error {
                    try ensureActiveGeneration(generation)
                    if case .deleteBlob = operation, case .notFound = error {
                        modelContext.delete(entry)
                        try saveContext()
                        flushedCount += 1
                        passProgress += 1
                        continue
                    }
                    entry.status = .failedPermanent
                    entry.lastError = error.localizedDescription
                    entry.updatedAt = now()
                    try saveContext()
                    blockKeys(for: entry, operation: operation, into: &blockedEntityKeys)
                }
            }

            if !recordEntries.isEmpty {
                do {
                    let batchResult = try await flushRecordBatch(
                        entries: recordEntries,
                        apiClient: apiClient,
                        credentials: credentials,
                        blockedEntityKeys: &blockedEntityKeys,
                        conflictRetries: &conflictRetries,
                        generation: generation
                    )
                    flushedCount += batchResult.flushedCount
                    passProgress += batchResult.progressCount
                } catch .proRequired {
                    return (flushedCount, true)
                }
            }

            if passProgress == 0 {
                break
            }
        }

        return (flushedCount, false)
    }

    private struct CoalescedRecordEntries {
        let entityType: EncryptedRecordType
        let recordID: String
        let entityKey: String
        var entries: [LocalOutboxEntry]
        var latestIsDelete: Bool
    }

    private struct PreparedRecordPush {
        let entityType: EncryptedRecordType
        let recordID: String
        let entityKey: String
        let coveredEntries: [LocalOutboxEntry]
        let item: PushRecordItemDTO
        let localUpdatedAt: Date
        let localDeletedAt: Date?
    }

    private func permanentlyBlockedBlobTargetKeys() throws(APIError) -> Set<String> {
        let failedRaw = OutboxStatus.failedPermanent.rawValue
        let blobRaw = OutboxEntityType.blob.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == failedRaw && $0.entityTypeRaw == blobRaw }
        )
        let entries: [LocalOutboxEntry]
        do {
            entries = try modelContext.fetch(descriptor)
        } catch {
            throw .localStorageFailed("Could not inspect permanently failed blob uploads.")
        }

        var blocked: Set<String> = []
        for entry in entries {
            guard let op = try? JSONDecoder().decode(OutboxOperation.self, from: entry.operationData),
                case .uploadEncryptedBlob = op
            else {
                continue
            }
            blockKeys(for: entry, operation: op, into: &blocked)
        }
        return blocked
    }

    private func flushRecordBatch(
        entries: [(LocalOutboxEntry, OutboxOperation)],
        apiClient: any APIClientProtocol,
        credentials: VaultSyncCredentials,
        blockedEntityKeys: inout Set<String>,
        conflictRetries: inout [String: Int],
        generation: UInt64
    ) async throws(APIError) -> (flushedCount: Int, progressCount: Int) {
        var coalescedByRecordID: [String: CoalescedRecordEntries] = [:]
        var orderedRecordIDs: [String] = []

        for (entry, operation) in entries {
            let entityType: EncryptedRecordType
            let rawRecordID: String
            let isDelete: Bool
            switch operation {
            case let .upsertRecord(type, id):
                entityType = type
                rawRecordID = id
                isDelete = false
            case let .deleteRecord(type, id):
                entityType = type
                rawRecordID = id
                isDelete = true
            case .uploadEncryptedBlob, .deleteBlob:
                continue
            }

            let recordID = entityType == .profile ? credentials.userID : rawRecordID
            let resolvedKey = entityKey(entityType.outboxEntityType, id: recordID)
            if blockedEntityKeys.contains(resolvedKey) || blockedEntityKeys.contains(entityKey(for: entry)) {
                continue
            }
            let normalizedID = recordID.lowercased()

            if var existing = coalescedByRecordID[normalizedID] {
                existing.entries.append(entry)
                existing.latestIsDelete = isDelete
                coalescedByRecordID[normalizedID] = existing
                continue
            }

            coalescedByRecordID[normalizedID] = CoalescedRecordEntries(
                entityType: entityType,
                recordID: recordID,
                entityKey: resolvedKey,
                entries: [entry],
                latestIsDelete: isDelete
            )
            orderedRecordIDs.append(normalizedID)
        }

        var finalBatch: [PreparedRecordPush] = []
        var skippedAndRemoved = 0
        var mutatedEntries = false
        var batchCiphertextBytes = 0

        for normalizedID in orderedRecordIDs {
            if finalBatch.count >= Self.maxPushBatchSize {
                break
            }
            guard let group = coalescedByRecordID[normalizedID] else { continue }
            do {
                guard
                    let built = try buildPushItem(
                        entityType: group.entityType,
                        recordID: group.recordID,
                        isDelete: group.latestIsDelete,
                        credentials: credentials
                    )
                else {
                    for entry in group.entries {
                        modelContext.delete(entry)
                    }
                    skippedAndRemoved += group.entries.count
                    mutatedEntries = true
                    continue
                }
                let itemBytes = built.item.ciphertext.count
                if !finalBatch.isEmpty && batchCiphertextBytes + itemBytes > Self.maxPushBatchBytes {
                    break
                }
                finalBatch.append(
                    PreparedRecordPush(
                        entityType: group.entityType,
                        recordID: group.recordID,
                        entityKey: group.entityKey,
                        coveredEntries: group.entries,
                        item: built.item,
                        localUpdatedAt: built.updatedAt,
                        localDeletedAt: built.deletedAt
                    )
                )
                batchCiphertextBytes += itemBytes
            } catch let error {
                for entry in group.entries {
                    entry.status = .failedPermanent
                    entry.lastError = error.localizedDescription
                    entry.updatedAt = now()
                    blockedEntityKeys.insert(entityKey(for: entry))
                }
                mutatedEntries = true
                blockedEntityKeys.insert(group.entityKey)
            }
        }

        if mutatedEntries {
            try saveContext()
        }

        guard !finalBatch.isEmpty else {
            return (0, skippedAndRemoved)
        }

        let batchEntryIDs = finalBatch.flatMap { $0.coveredEntries.map(\.id) }
        let batchEntityKeys = finalBatch.map(\.entityKey)
        for id in batchEntryIDs { inFlightOutboxEntryIDs.insert(id) }
        for key in batchEntityKeys { inFlightOutboxEntityKeys.insert(key) }
        defer {
            for id in batchEntryIDs { inFlightOutboxEntryIDs.remove(id) }
            for key in batchEntityKeys { inFlightOutboxEntityKeys.remove(key) }
        }

        let response: PushRecordsResultDTO
        do {
            response = try await apiClient.pushRecords(finalBatch.map(\.item))
        } catch .unauthenticated {
            throw .unauthenticated
        } catch .cancelled {
            throw .cancelled
        } catch let .proRequired(message) {
            throw .proRequired(message)
        } catch let error where error.isRetryable {
            try ensureActiveGeneration(generation)
            for prepared in finalBatch {
                for entry in prepared.coveredEntries {
                    markEntryRetryable(entry, error: error)
                }
                blockedEntityKeys.insert(prepared.entityKey)
            }
            try saveContext()
            return (0, skippedAndRemoved)
        } catch let error {
            try ensureActiveGeneration(generation)
            for prepared in finalBatch {
                for entry in prepared.coveredEntries {
                    entry.status = .failedPermanent
                    entry.lastError = error.localizedDescription
                    entry.updatedAt = now()
                }
                blockedEntityKeys.insert(prepared.entityKey)
            }
            try saveContext()
            return (0, skippedAndRemoved)
        }

        try ensureActiveGeneration(generation)

        let preparedMap = Dictionary(uniqueKeysWithValues: finalBatch.map { ($0.recordID.lowercased(), $0) })

        // Decrypt all conflict envelopes before mutating SwiftData so decryption failures leave modelContext clean.
        var decryptedConflicts:
            [(prepared: PreparedRecordPush, conflict: RecordConflictDTO, envelope: EncryptedRecordEnvelope)] = []
        decryptedConflicts.reserveCapacity(response.conflicts.count)
        for conflict in response.conflicts {
            let key = conflict.recordID.lowercased()
            guard let prepared = preparedMap[key] else { continue }
            let serverRecord = conflict.serverRecord
            let serverEnvelope = try EncryptedRecordEnvelope.decrypt(
                serverRecord.ciphertext,
                masterKey: credentials.masterKey,
                userID: credentials.userID,
                recordID: serverRecord.recordID,
                version: serverRecord.version
            )
            decryptedConflicts.append((prepared, conflict, serverEnvelope))
        }

        var committedCount = 0
        var conflictProgress = 0
        var handledIDs: Set<String> = []

        for committed in response.committed {
            let key = committed.recordID.lowercased()
            handledIDs.insert(key)
            guard let prepared = preparedMap[key] else { continue }
            try updateLocalRecordVersion(
                entityType: prepared.entityType,
                recordID: prepared.recordID,
                version: committed.version,
                syncSeq: committed.syncSeq
            )
            for entry in prepared.coveredEntries {
                modelContext.delete(entry)
            }
            committedCount += 1
        }

        for item in decryptedConflicts {
            handledIDs.insert(item.conflict.recordID.lowercased())
            let resolved = try resolveRecordConflict(
                prepared: item.prepared,
                conflict: item.conflict,
                serverEnvelope: item.envelope,
                credentials: credentials,
                conflictRetries: &conflictRetries,
                blockedEntityKeys: &blockedEntityKeys
            )
            if resolved.flushed {
                committedCount += 1
            }
            if resolved.retryImmediately || resolved.flushed {
                conflictProgress += 1
            }
        }

        // Guard against any prepared record omitted from both committed and conflicts by blocking it for retry.
        for prepared in finalBatch where !handledIDs.contains(prepared.recordID.lowercased()) {
            blockedEntityKeys.insert(prepared.entityKey)
        }

        do {
            try saveContext()
        } catch {
            modelContext.rollback()
            throw error
        }
        return (committedCount, skippedAndRemoved + committedCount + conflictProgress)
    }

    private func resolveRecordConflict(
        prepared: PreparedRecordPush,
        conflict: RecordConflictDTO,
        serverEnvelope: EncryptedRecordEnvelope,
        credentials: VaultSyncCredentials,
        conflictRetries: inout [String: Int],
        blockedEntityKeys: inout Set<String>
    ) throws(APIError) -> (flushed: Bool, retryImmediately: Bool) {
        let serverRecord = conflict.serverRecord

        try updateLocalRecordVersion(
            entityType: prepared.entityType,
            recordID: prepared.recordID,
            version: serverRecord.version,
            syncSeq: serverRecord.syncSeq
        )

        let serverDeleted = serverRecord.deletedAt != nil || serverEnvelope.deletedAt != nil
        let coveredIDs = Set(prepared.coveredEntries.map(\.id))
        let newerPendingKeys = try activePendingEntityKeys(excludingEntryIDs: coveredIDs)
        let hasNewerPending = newerPendingKeys.contains(prepared.entityKey)

        if serverDeleted || hasNewerPending {
            let effectivePendingKeys = serverDeleted ? Set<String>() : newerPendingKeys
            if let touchedBookID = try applyDecryptedEnvelope(
                serverEnvelope,
                record: serverRecord,
                userID: credentials.userID,
                pendingEntityKeys: effectivePendingKeys
            ) {
                try recomputeBookNotesCount(bookID: touchedBookID)
            }
            for entry in prepared.coveredEntries {
                modelContext.delete(entry)
            }
            return (flushed: true, retryImmediately: false)
        }

        let localDeleted = prepared.localDeletedAt != nil
        let localWins: Bool
        if localDeleted {
            localWins = prepared.localUpdatedAt >= serverEnvelope.updatedAt
        } else {
            localWins = prepared.localUpdatedAt > serverEnvelope.updatedAt
        }

        if !localWins {
            if let touchedBookID = try applyDecryptedEnvelope(
                serverEnvelope,
                record: serverRecord,
                userID: credentials.userID,
                pendingEntityKeys: []
            ) {
                try recomputeBookNotesCount(bookID: touchedBookID)
            }
            for entry in prepared.coveredEntries {
                modelContext.delete(entry)
            }
            return (flushed: true, retryImmediately: false)
        }

        let key = prepared.recordID.lowercased()
        let attempts = (conflictRetries[key] ?? 0) + 1
        conflictRetries[key] = attempts
        if attempts >= Self.maxConflictRetriesPerRecord {
            for entry in prepared.coveredEntries {
                markEntryRetryable(entry, error: .unavailable("Sync conflict persisted; will retry shortly."))
            }
            blockedEntityKeys.insert(prepared.entityKey)
            return (flushed: false, retryImmediately: false)
        }

        return (flushed: false, retryImmediately: true)
    }

    private func executeBlobOutboxEntry(
        _ entry: LocalOutboxEntry,
        operation: OutboxOperation,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        credentials: VaultSyncCredentials,
        generation: UInt64
    ) async throws(APIError) {
        switch operation {
        case var .uploadEncryptedBlob(payload):
            try await executeEncryptedBlobUpload(
                entry: entry,
                payload: &payload,
                apiClient: apiClient,
                mediaClient: mediaClient,
                credentials: credentials,
                generation: generation
            )
        case let .deleteBlob(blobID):
            try await apiClient.deleteBlob(blobID: blobID)
        case .upsertRecord, .deleteRecord:
            break
        }
    }

    private func executeEncryptedBlobUpload(
        entry: LocalOutboxEntry,
        payload: inout EncryptedBlobUploadPayload,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol,
        credentials: VaultSyncCredentials,
        generation: UInt64
    ) async throws(APIError) {
        let localURL = URL(fileURLWithPath: payload.localFilePath)
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw .notFound("Local media file is missing.")
        }

        let tempEncURL = FileManager.default.temporaryDirectory
            .appending(path: "enc-upload-\(payload.blobID)-\(UUIDv7.generate()).enc")
        defer { try? FileManager.default.removeItem(at: tempEncURL) }

        let masterKey = credentials.masterKey
        let userID = credentials.userID
        let blobID = payload.blobID
        let encryptTask = Task.detached(priority: .userInitiated) { () throws -> Int64 in
            try Task.checkCancellation()
            do {
                try VaultCrypto.encryptBlobFile(
                    from: localURL,
                    to: tempEncURL,
                    masterKey: masterKey,
                    userID: userID,
                    blobID: blobID
                )
            } catch {
                throw APIError.failedPrecondition("Could not encrypt media file for upload.")
            }

            try Task.checkCancellation()
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: tempEncURL.path)
                guard let sizeNumber = attrs[.size] as? NSNumber else {
                    throw APIError.localStorageFailed("Could not determine encrypted blob size.")
                }
                return sizeNumber.int64Value
            } catch let apiError as APIError {
                throw apiError
            } catch {
                throw APIError.localStorageFailed("Could not inspect encrypted media file.")
            }
        }

        let encryptedSizeBytes: Int64
        do {
            encryptedSizeBytes = try await withTaskCancellationHandler {
                try await encryptTask.value
            } onCancel: {
                encryptTask.cancel()
            }
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .failedPrecondition("Could not encrypt media file for upload.")
        }
        try ensureActiveGeneration(generation)

        guard encryptedSizeBytes >= Self.minEncryptedBlobBytes && encryptedSizeBytes <= Self.maxEncryptedBlobBytes
        else {
            throw .invalidArgument("Encrypted media file exceeds the 10 MiB blob limit.")
        }

        let uploadInfo: SignedUploadInfo
        if let existing = payload.signedUpload,
            existing.expiresAt > now().addingTimeInterval(15),
            existing.maxBytes == encryptedSizeBytes
        {
            uploadInfo = existing
        } else {
            let minted = try await apiClient.initBlobUpload(
                blobID: payload.blobID,
                sizeBytes: encryptedSizeBytes
            )
            try ensureActiveGeneration(generation)
            payload.signedUpload = minted
            try persistBlobPayload(payload, into: entry)
            try saveContext()
            uploadInfo = minted
        }

        do {
            try await mediaClient.uploadFile(from: tempEncURL, to: uploadInfo)
        } catch .mediaTransferFailed(403) where payload.signedURLRefreshCount < 2 {
            try ensureActiveGeneration(generation)
            payload.signedUpload = nil
            payload.signedURLRefreshCount += 1
            try persistBlobPayload(payload, into: entry)
            try saveContext()
            throw .unavailable("Encrypted upload URL expired; retrying.")
        }
    }

    private func buildPushItem(
        entityType: EncryptedRecordType,
        recordID: String,
        isDelete: Bool,
        credentials: VaultSyncCredentials
    ) throws(APIError) -> (item: PushRecordItemDTO, updatedAt: Date, deletedAt: Date?)? {
        let envelope: EncryptedRecordEnvelope
        let currentVersion: Int64
        let updatedAt: Date
        let deletedAt: Date?

        switch entityType {
        case .book:
            guard let book = try fetchBook(id: recordID) else { return nil }
            currentVersion = book.recordVersion
            updatedAt = book.updatedAt
            deletedAt = book.deletedAt
            if isDelete || book.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .book, deletedAt: book.deletedAt ?? book.updatedAt, updatedAt: book.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .book,
                    updatedAt: book.updatedAt,
                    payload: .book(
                        BookRecordPayload(
                            id: book.id,
                            catalogBookID: book.catalogBookID,
                            title: book.title,
                            author: book.author,
                            publishedYear: book.publishedYear,
                            pageCount: book.pageCount,
                            currentPage: book.currentPage,
                            progressPercent: book.progressPercent,
                            statusRaw: book.statusRaw,
                            coverURLString: book.coverURLString,
                            customCoverBlobID: book.customCoverBlobID,
                            skillNames: book.skillNames,
                            startedAt: book.startedAt,
                            finishedAt: book.finishedAt,
                            createdAt: book.createdAt
                        )
                    )
                )
            }

        case .note:
            guard let note = try fetchNote(id: recordID) else { return nil }
            currentVersion = note.recordVersion
            updatedAt = note.updatedAt
            deletedAt = note.deletedAt
            if isDelete || note.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .note, deletedAt: note.deletedAt ?? note.updatedAt, updatedAt: note.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .note,
                    updatedAt: note.updatedAt,
                    payload: .note(
                        NoteRecordPayload(
                            id: note.id,
                            userBookID: note.userBookID,
                            kindRaw: note.kindRaw,
                            content: note.content,
                            aiSummary: note.aiSummary,
                            waveformPeaks: note.waveformPeaks,
                            audioDurationSec: note.audioDurationSec,
                            audioSizeBytes: note.audioSizeBytes,
                            audioBlobID: note.audioBlobID,
                            transcriptionStatusRaw: note.transcriptionStatusRaw,
                            transcriptionError: note.transcriptionError,
                            createdAt: note.createdAt,
                            contentUpdatedAt: note.contentUpdatedAt
                        )
                    )
                )
            }

        case .quote:
            guard let quote = try fetchQuote(id: recordID) else { return nil }
            currentVersion = quote.recordVersion
            updatedAt = quote.updatedAt
            deletedAt = quote.deletedAt
            if isDelete || quote.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .quote, deletedAt: quote.deletedAt ?? quote.updatedAt, updatedAt: quote.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .quote,
                    updatedAt: quote.updatedAt,
                    payload: .quote(
                        QuoteRecordPayload(
                            id: quote.id,
                            userBookID: quote.userBookID,
                            text: quote.text,
                            location: quote.location,
                            note: quote.note,
                            createdAt: quote.createdAt
                        )
                    )
                )
            }

        case .askNoteThread:
            guard let thread = try fetchAskNoteThread(id: recordID) else { return nil }
            currentVersion = thread.recordVersion
            updatedAt = thread.updatedAt
            deletedAt = thread.deletedAt
            if isDelete || thread.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .askNoteThread,
                    deletedAt: thread.deletedAt ?? thread.updatedAt,
                    updatedAt: thread.updatedAt
                )
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .askNoteThread,
                    updatedAt: thread.updatedAt,
                    payload: .askNoteThread(
                        AskNoteThreadRecordPayload(
                            id: thread.id,
                            userBookID: thread.userBookID,
                            title: thread.title,
                            createdAt: thread.createdAt
                        )
                    )
                )
            }

        case .askNoteMessage:
            guard let message = try fetchAskNoteMessage(id: recordID) else { return nil }
            currentVersion = message.recordVersion
            updatedAt = message.updatedAt
            deletedAt = message.deletedAt
            if isDelete || message.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .askNoteMessage,
                    deletedAt: message.deletedAt ?? message.updatedAt,
                    updatedAt: message.updatedAt
                )
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .askNoteMessage,
                    updatedAt: message.updatedAt,
                    payload: .askNoteMessage(
                        AskNoteMessageRecordPayload(
                            id: message.id,
                            userBookID: message.userBookID,
                            threadID: message.threadID,
                            roleRaw: message.roleRaw,
                            text: message.text,
                            directQuotes: message.directQuotes,
                            relatedNoteIDs: message.relatedNoteIDs,
                            insufficientNotes: message.insufficientNotes,
                            createdAt: message.createdAt
                        )
                    )
                )
            }

        case .reflection:
            guard let reflection = try fetchReflection(id: recordID) else { return nil }
            currentVersion = reflection.recordVersion
            updatedAt = reflection.updatedAt
            deletedAt = reflection.deletedAt
            if isDelete || reflection.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .reflection, deletedAt: reflection.deletedAt ?? reflection.updatedAt,
                    updatedAt: reflection.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .reflection,
                    updatedAt: reflection.updatedAt,
                    payload: .reflection(
                        ReflectionRecordPayload(
                            id: reflection.id,
                            userBookID: reflection.userBookID,
                            version: reflection.version,
                            statusRaw: reflection.statusRaw,
                            whatStayed: reflection.whatStayed,
                            whereStuck: reflection.whereStuck,
                            ahaMoments: reflection.ahaMoments,
                            personalConnections: reflection.personalConnections,
                            summaryShort: reflection.summaryShort,
                            usesStructuredThemes: reflection.usesStructuredThemes,
                            themes: reflection.themes,
                            personalConnectionsAnswerID: reflection.personalConnectionsAnswerID,
                            sourceNoteFingerprints: reflection.sourceNoteFingerprints,
                            stale: reflection.stale,
                            generatedAt: reflection.generatedAt
                        )
                    )
                )
            }

        case .action:
            guard let action = try fetchAction(id: recordID) else { return nil }
            currentVersion = action.recordVersion
            updatedAt = action.updatedAt
            deletedAt = action.deletedAt
            if isDelete || action.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .action, deletedAt: action.deletedAt ?? action.updatedAt, updatedAt: action.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .action,
                    updatedAt: action.updatedAt,
                    payload: .action(
                        ActionRecordPayload(
                            id: action.id,
                            userBookID: action.userBookID,
                            reflectionID: action.reflectionID,
                            text: action.text,
                            isCompleted: action.isCompleted,
                            completedAt: action.completedAt,
                            isUserEdited: action.isUserEdited,
                            confirmationStateRaw: action.confirmationStateRaw,
                            sortOrder: action.sortOrder
                        )
                    )
                )
            }

        case .reflectAnswer:
            guard let answer = try fetchReflectAnswer(id: recordID) else { return nil }
            currentVersion = answer.recordVersion
            updatedAt = answer.updatedAt
            deletedAt = answer.deletedAt
            if isDelete || answer.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .reflectAnswer,
                    deletedAt: answer.deletedAt ?? answer.updatedAt,
                    updatedAt: answer.updatedAt
                )
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .reflectAnswer,
                    updatedAt: answer.updatedAt,
                    payload: .reflectAnswer(
                        ReflectAnswerRecordPayload(
                            id: answer.id,
                            userBookID: answer.userBookID,
                            question: answer.question,
                            answer: answer.answer,
                            relatedNoteIDs: answer.relatedNoteIDs,
                            answeredAt: answer.answeredAt
                        )
                    )
                )
            }

        case .insightSnapshot:
            guard let snapshot = try fetchInsightSnapshot(id: recordID) else { return nil }
            currentVersion = snapshot.recordVersion
            updatedAt = snapshot.updatedAt
            deletedAt = snapshot.deletedAt
            if isDelete || snapshot.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .insightSnapshot, deletedAt: snapshot.deletedAt ?? snapshot.updatedAt,
                    updatedAt: snapshot.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .insightSnapshot,
                    updatedAt: snapshot.updatedAt,
                    payload: .insightSnapshot(
                        InsightSnapshotRecordPayload(
                            id: snapshot.id,
                            periodRaw: snapshot.periodRaw,
                            statusRaw: snapshot.statusRaw,
                            keyInsight: snapshot.keyInsight,
                            generatedAt: snapshot.generatedAt
                        )
                    )
                )
            }

        case .profile:
            guard let profile = try fetchLibraryProfile(for: recordID) else { return nil }
            currentVersion = profile.recordVersion
            updatedAt = profile.updatedAt
            deletedAt = nil
            envelope = EncryptedRecordEnvelope(
                entityType: .profile,
                updatedAt: profile.updatedAt,
                payload: .profile(
                    ProfileRecordPayload(
                        displayName: profile.displayName,
                        roleHeadline: profile.roleHeadline,
                        bio: profile.bio,
                        avatarBlobID: profile.avatarBlobID,
                        focusSkillNames: profile.focusSkillNames
                    )
                )
            )

        case .skill:
            guard let skill = try fetchSkill(id: recordID) else { return nil }
            currentVersion = skill.recordVersion
            updatedAt = skill.updatedAt
            deletedAt = skill.deletedAt
            if isDelete || skill.deletedAt != nil {
                envelope = .tombstone(
                    entityType: .skill, deletedAt: skill.deletedAt ?? skill.updatedAt, updatedAt: skill.updatedAt)
            } else {
                envelope = EncryptedRecordEnvelope(
                    entityType: .skill,
                    updatedAt: skill.updatedAt,
                    payload: .skill(
                        SkillRecordPayload(
                            id: skill.id,
                            name: skill.name
                        )
                    )
                )
            }
        }

        let expectedVersion = UInt64(max(0, currentVersion))
        let nextVersion = expectedVersion + 1
        let ciphertext = try envelope.encrypt(
            masterKey: credentials.masterKey,
            userID: credentials.userID,
            recordID: recordID,
            version: nextVersion
        )
        let item = PushRecordItemDTO(
            recordID: recordID,
            expectedVersion: expectedVersion,
            version: nextVersion,
            ciphertext: ciphertext,
            deleted: envelope.deletedAt != nil
        )
        return (item, updatedAt, deletedAt)
    }

    private func fetchVersionedRecord(
        entityType: EncryptedRecordType,
        recordID: String
    ) throws(APIError) -> (any SyncVersionedModel)? {
        switch entityType {
        case .book: try fetchBook(id: recordID)
        case .note: try fetchNote(id: recordID)
        case .quote: try fetchQuote(id: recordID)
        case .askNoteThread: try fetchAskNoteThread(id: recordID)
        case .askNoteMessage: try fetchAskNoteMessage(id: recordID)
        case .reflection: try fetchReflection(id: recordID)
        case .action: try fetchAction(id: recordID)
        case .reflectAnswer: try fetchReflectAnswer(id: recordID)
        case .insightSnapshot: try fetchInsightSnapshot(id: recordID)
        case .profile: try fetchLibraryProfile(for: recordID)
        case .skill: try fetchSkill(id: recordID)
        }
    }

    private func updateLocalRecordVersion(
        entityType: EncryptedRecordType,
        recordID: String,
        version: UInt64,
        syncSeq: Int64
    ) throws(APIError) {
        guard let record = try fetchVersionedRecord(entityType: entityType, recordID: recordID) else {
            return
        }
        record.recordVersion = max(record.recordVersion, Int64(version))
        record.syncSeq = max(record.syncSeq, syncSeq)
    }

    private func persistBlobPayload(
        _ payload: EncryptedBlobUploadPayload,
        into entry: LocalOutboxEntry
    ) throws(APIError) {
        do {
            entry.operationData = try JSONEncoder().encode(OutboxOperation.uploadEncryptedBlob(payload))
            entry.updatedAt = now()
        } catch {
            throw .localStorageFailed("Could not update blob upload progress in outbox.")
        }
    }

    private func markEntryRetryable(_ entry: LocalOutboxEntry, error: APIError) {
        entry.attemptCount += 1
        entry.lastError = error.localizedDescription
        let backoffSeconds = min(300.0, pow(2.0, Double(min(entry.attemptCount, 8))))
        entry.nextRetryAt = now().addingTimeInterval(backoffSeconds)
        entry.updatedAt = now()
    }

    func prunePendingBlobUploads(blobID: String) throws(APIError) -> Bool {
        let typeRaw = OutboxEntityType.blob.rawValue
        let targetID = blobID
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.entityTypeRaw == typeRaw && $0.entityID == targetID }
        )
        let matching: [LocalOutboxEntry]
        do {
            matching = try modelContext.fetch(descriptor)
        } catch {
            throw .localStorageFailed("Could not inspect pending blob uploads.")
        }

        var removedUpload = false
        for entry in matching where !inFlightOutboxEntryIDs.contains(entry.id) {
            if let op = try? JSONDecoder().decode(OutboxOperation.self, from: entry.operationData),
                case .uploadEncryptedBlob = op
            {
                modelContext.delete(entry)
                removedUpload = true
            }
        }
        return removedUpload
    }

    private func blockKeys(
        for entry: LocalOutboxEntry,
        operation: OutboxOperation,
        into blockedEntityKeys: inout Set<String>
    ) {
        blockedEntityKeys.insert(entityKey(for: entry))
        if case let .uploadEncryptedBlob(payload) = operation {
            blockedEntityKeys.insert(entityKey(payload.targetEntityType.outboxEntityType, id: payload.targetEntityID))
        }
    }

    func entityKey(for entry: LocalOutboxEntry) -> String {
        entityKey(entry.entityType, id: entry.entityID)
    }

    func entityKey(_ entityType: OutboxEntityType, id: String) -> String {
        if entityType == .profile {
            return OutboxEntityType.profile.rawValue
        }
        return "\(entityType.rawValue):\(id)"
    }
}
