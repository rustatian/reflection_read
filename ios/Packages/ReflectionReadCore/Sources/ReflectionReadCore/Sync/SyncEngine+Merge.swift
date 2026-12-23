import Foundation
import SwiftData

extension SyncEngine {
    func pullRecords(
        apiClient: any APIClientProtocol,
        credentials: VaultSyncCredentials,
        generation: UInt64
    ) async throws(APIError) -> (pages: Int, finalCursor: Int64, latestProfile: ReaderProfile?) {
        var cursor = try currentCursor()
        var pagesPulled = 0
        var latestProfile: ReaderProfile?

        while true {
            try ensureActiveGeneration(generation)
            let previousCursor = cursor
            let page = try await apiClient.pullRecords(cursor: cursor, limit: 200)
            try ensureActiveGeneration(generation)

            // Decrypt the full page before mutating SwiftData so decryption failures never advance the cursor.
            var decryptedRecords: [(EncryptedRecordDTO, EncryptedRecordEnvelope)] = []
            decryptedRecords.reserveCapacity(page.records.count)
            for record in page.records {
                let envelope = try EncryptedRecordEnvelope.decrypt(
                    record.ciphertext,
                    masterKey: credentials.masterKey,
                    userID: credentials.userID,
                    recordID: record.recordID,
                    version: record.version
                )
                decryptedRecords.append((record, envelope))
            }

            let pendingKeys = try activePendingEntityKeys(excludingEntryIDs: [])
            var touchedNoteBookIDs: Set<String> = []
            var deferredTombstonedNoteIDs: Set<String> = []

            for (record, envelope) in decryptedRecords {
                if let touchedBookID = try applyDecryptedEnvelope(
                    envelope,
                    record: record,
                    userID: credentials.userID,
                    pendingEntityKeys: pendingKeys,
                    ignoredTombstonedNoteIDs: deferredTombstonedNoteIDs,
                    onDeferredNoteTombstone: { deferredTombstonedNoteIDs.insert($0) }
                ) {
                    touchedNoteBookIDs.insert(touchedBookID)
                }
            }

            if !deferredTombstonedNoteIDs.isEmpty {
                let candidateIDs = Array(deferredTombstonedNoteIDs)
                var descriptor = FetchDescriptor<LocalNote>(
                    predicate: #Predicate { candidateIDs.contains($0.id) && $0.deletedAt != nil }
                )
                descriptor.propertiesToFetch = [\.id, \.userBookID]
                let stillTombstoned: [LocalNote]
                do {
                    stillTombstoned = try modelContext.fetch(descriptor)
                } catch {
                    throw .localStorageFailed("Could not fetch notes.")
                }
                if !stillTombstoned.isEmpty {
                    let stillTombstonedNoteIDs = Set(stillTombstoned.map(\.id))
                    let hasOrphanPlaceholder = stillTombstoned.contains {
                        $0.userBookID == LocalNote.tombstonePlaceholderBookID
                    }
                    let affectedBookIDs: Set<String>? =
                        hasOrphanPlaceholder ? nil : Set(stillTombstoned.map(\.userBookID))
                    try pruneReflectionThemesAfterNoteDeletions(
                        bookIDs: affectedBookIDs,
                        deletedNoteIDs: stillTombstonedNoteIDs,
                        timestamp: page.serverTime,
                        enqueueSync: false
                    )
                }
            }

            for bookID in touchedNoteBookIDs {
                try recomputeBookNotesCount(bookID: bookID)
            }
            if let profile = page.profile {
                if try upsertAccountMetadata(profile, entitlement: page.entitlement) {
                    latestProfile = profile
                }
            } else if let entitlement = page.entitlement {
                try upsertEntitlement(entitlement)
            }

            let syncState = try fetchOrCreateSyncState()
            syncState.cursor = max(syncState.cursor, page.nextCursor)
            syncState.lastSyncedAt = page.serverTime
            try saveContext()

            pagesPulled += 1
            cursor = syncState.cursor

            if !page.hasMore || page.nextCursor <= previousCursor {
                break
            }
        }

        return (pagesPulled, cursor, latestProfile)
    }

    @discardableResult
    func applyDecryptedEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        userID: String,
        pendingEntityKeys: Set<String>,
        ignoredTombstonedNoteIDs: Set<String> = [],
        onDeferredNoteTombstone: ((String) -> Void)? = nil
    ) throws(APIError) -> String? {
        guard let entityType = envelope.entityType else {
            Self.logger.notice("Skipping unknown encrypted entity type: \(envelope.entityTypeRaw, privacy: .public)")
            return nil
        }

        let isTombstone = record.deletedAt != nil || envelope.deletedAt != nil
        let effectiveDeletedAt = envelope.deletedAt ?? record.deletedAt

        switch entityType {
        case .book:
            return try applyRemoteBookEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )

        case .note:
            return try applyRemoteNoteEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys,
                onDeferredNoteTombstone: onDeferredNoteTombstone
            )

        case .quote:
            try applyRemoteQuoteEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .askNoteThread:
            try applyRemoteAskNoteThreadEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .askNoteMessage:
            try applyRemoteAskNoteMessageEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .reflection:
            try applyRemoteReflectionEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys,
                ignoredTombstonedNoteIDs: ignoredTombstonedNoteIDs
            )
            return nil

        case .action:
            try applyRemoteActionEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .reflectAnswer:
            try applyRemoteReflectAnswerEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .insightSnapshot:
            try applyRemoteInsightSnapshotEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .profile:
            try applyRemoteProfileEnvelope(
                envelope,
                record: record,
                userID: userID,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .skill:
            try applyRemoteSkillEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt
            )
            return nil
        }
    }

    private enum RemoteMergeDecision<T> {
        case skip
        case apply(T?)
    }

    private func prepareRemoteMerge<T: SyncableRecordModel>(
        existing: T?,
        entityType: OutboxEntityType,
        record: EncryptedRecordDTO,
        envelope: EncryptedRecordEnvelope,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>,
        onTombstone: (T) throws(APIError) -> Void = { _ in }
    ) throws(APIError) -> RemoteMergeDecision<T> {
        if let existing,
            shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record)
        {
            return .skip
        }

        if isTombstone {
            guard let existing else { return .skip }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            try onTombstone(existing)
            try prunePendingOutbox(entityType: entityType, entityID: record.recordID)
            return .skip
        }

        let key = entityKey(entityType, id: record.recordID)
        if let existing, pendingEntityKeys.contains(key) {
            let localWins =
                existing.deletedAt != nil
                ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return .skip
            }
            try prunePendingOutbox(entityType: entityType, entityID: record.recordID)
        }

        return .apply(existing)
    }

    private func reconcileSupersededLocalMedia(
        oldBlobID: String?,
        newBlobID: String?,
        localPath: inout String?
    ) throws(APIError) {
        guard oldBlobID != newBlobID else { return }
        var blobInFlight = false
        if let oldBlobID, !oldBlobID.isEmpty {
            blobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: oldBlobID))
            _ = try prunePendingBlobUploads(blobID: oldBlobID)
            if blobInFlight {
                try scheduleBlobDeletion(blobID: oldBlobID, timestamp: now())
            }
        }
        if !blobInFlight, let oldPath = localPath, !oldPath.isEmpty {
            try? FileManager.default.removeItem(atPath: oldPath)
            localPath = nil
        }
    }

    private func removeTombstonedLocalMedia(
        blobID: inout String?,
        entityKey key: String,
        localPath: inout String?
    ) throws(APIError) {
        let existingBlobID = blobID
        blobID = nil
        var blobInFlight = false
        if let existingBlobID, !existingBlobID.isEmpty {
            blobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: existingBlobID))
            _ = try prunePendingBlobUploads(blobID: existingBlobID)
        }
        if !inFlightOutboxEntityKeys.contains(key),
            !blobInFlight,
            let path = localPath,
            !path.isEmpty
        {
            try? FileManager.default.removeItem(atPath: path)
            localPath = nil
        }
    }

    func cleanupLocalMediaIfSupersededOrDeleted(for payload: EncryptedBlobUploadPayload) throws(APIError) {
        var pathToDelete: String?
        switch payload.targetEntityType {
        case .book:
            if let book = try fetchBook(id: payload.targetEntityID),
                book.deletedAt != nil || book.customCoverBlobID != payload.blobID,
                book.customCoverLocalPath == payload.localFilePath
            {
                pathToDelete = book.customCoverLocalPath
                book.customCoverLocalPath = nil
            }
        case .note:
            if let note = try fetchNote(id: payload.targetEntityID),
                note.deletedAt != nil || note.audioBlobID != payload.blobID,
                note.localAudioPath == payload.localFilePath
            {
                pathToDelete = note.localAudioPath
                note.localAudioPath = nil
            }
        case .profile:
            if let profile = try fetchLibraryProfile(for: payload.targetEntityID),
                profile.avatarBlobID != payload.blobID,
                profile.avatarLocalPath == payload.localFilePath
            {
                pathToDelete = profile.avatarLocalPath
                profile.avatarLocalPath = nil
            }
        case .quote, .askNoteThread, .askNoteMessage, .reflection, .action, .reflectAnswer, .insightSnapshot, .skill:
            break
        }
        if let pathToDelete, !pathToDelete.isEmpty {
            try? FileManager.default.removeItem(atPath: pathToDelete)
        }
    }

    private func applyRemoteBookEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) -> String? {
        let existing = try fetchBook(id: record.recordID)
        let decision = try prepareRemoteMerge(
            existing: existing,
            entityType: .book,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        ) { book throws(APIError) in
            book.coverURLString = nil
            try removeTombstonedLocalMedia(
                blobID: &book.customCoverBlobID,
                entityKey: entityKey(.book, id: record.recordID),
                localPath: &book.customCoverLocalPath
            )
            for note in try fetchNotes(forBookID: record.recordID) where note.deletedAt == nil {
                note.deletedAt = book.deletedAt
                note.updatedAt = envelope.updatedAt
                try removeTombstonedLocalMedia(
                    blobID: &note.audioBlobID,
                    entityKey: entityKey(.note, id: note.id),
                    localPath: &note.localAudioPath
                )
                try prunePendingOutbox(entityType: .note, entityID: note.id)
            }
            for reflection in try fetchReflections(forBookID: record.recordID) where reflection.deletedAt == nil {
                reflection.deletedAt = book.deletedAt
                reflection.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .reflection, entityID: reflection.id)
            }
            for action in try fetchActions(forBookID: record.recordID) where action.deletedAt == nil {
                action.deletedAt = book.deletedAt
                action.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .action, entityID: action.id)
            }
            for answer in try fetchReflectAnswers(forBookID: record.recordID) where answer.deletedAt == nil {
                answer.deletedAt = book.deletedAt
                answer.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .reflectAnswer, entityID: answer.id)
            }
            for quote in try fetchQuotes(forBookID: record.recordID) where quote.deletedAt == nil {
                quote.deletedAt = book.deletedAt
                quote.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .quote, entityID: quote.id)
            }
            for askThread in try fetchAskNoteThreads(forBookID: record.recordID) where askThread.deletedAt == nil {
                askThread.deletedAt = book.deletedAt
                askThread.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .askNoteThread, entityID: askThread.id)
            }
            for askMessage in try fetchAskNoteMessages(forBookID: record.recordID) where askMessage.deletedAt == nil {
                askMessage.deletedAt = book.deletedAt
                askMessage.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .askNoteMessage, entityID: askMessage.id)
            }
        }
        guard case let .apply(existingBook) = decision, case let .book(payload) = envelope.payload else {
            return nil
        }

        let book =
            existingBook
            ?? {
                let inserted = LocalBook(id: payload.id, title: payload.title, author: payload.author)
                modelContext.insert(inserted)
                return inserted
            }()

        try reconcileSupersededLocalMedia(
            oldBlobID: book.customCoverBlobID,
            newBlobID: payload.customCoverBlobID,
            localPath: &book.customCoverLocalPath
        )

        book.catalogBookID = payload.catalogBookID
        book.title = payload.title
        book.author = payload.author
        book.publishedYear = payload.publishedYear
        book.pageCount = payload.pageCount
        book.currentPage = payload.currentPage
        book.progressPercent = payload.progressPercent
        book.statusRaw = payload.statusRaw
        book.coverURLString = payload.coverURLString
        book.customCoverBlobID = payload.customCoverBlobID
        book.skillNames = payload.skillNames
        book.startedAt = payload.startedAt
        book.finishedAt = payload.finishedAt
        book.createdAt = payload.createdAt
        book.updatedAt = envelope.updatedAt
        book.deletedAt = nil
        book.recordVersion = max(book.recordVersion, Int64(record.version))
        book.syncSeq = max(book.syncSeq, record.syncSeq)
        return book.id
    }

    private func applyRemoteNoteEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>,
        onDeferredNoteTombstone: ((String) -> Void)? = nil
    ) throws(APIError) -> String? {
        let existing = try fetchNote(id: record.recordID)
        var tombstonedBookID: String?
        var deferredNoteDeletion: (id: String, bookIDs: Set<String>?)?
        let decision = try prepareRemoteMerge(
            existing: existing,
            entityType: .note,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        ) { note throws(APIError) in
            tombstonedBookID = note.userBookID
            try removeTombstonedLocalMedia(
                blobID: &note.audioBlobID,
                entityKey: entityKey(.note, id: record.recordID),
                localPath: &note.localAudioPath
            )
            deferredNoteDeletion = (id: note.id, bookIDs: [note.userBookID])
        }
        if isTombstone, existing == nil {
            let effectiveDeletedAt = deletedAt ?? envelope.updatedAt
            let placeholder = LocalNote(
                id: record.recordID,
                userBookID: LocalNote.tombstonePlaceholderBookID,
                kind: .unspecified,
                content: "",
                createdAt: effectiveDeletedAt,
                updatedAt: envelope.updatedAt,
                deletedAt: effectiveDeletedAt,
                syncSeq: record.syncSeq,
                recordVersion: Int64(record.version)
            )
            modelContext.insert(placeholder)
            deferredNoteDeletion = (id: record.recordID, bookIDs: nil)
        }
        if let deferredNoteDeletion {
            if let onDeferredNoteTombstone {
                onDeferredNoteTombstone(deferredNoteDeletion.id)
            } else {
                try pruneReflectionThemesAfterNoteDeletions(
                    bookIDs: deferredNoteDeletion.bookIDs,
                    deletedNoteIDs: [deferredNoteDeletion.id],
                    timestamp: envelope.updatedAt,
                    enqueueSync: false
                )
            }
        }
        guard case let .apply(existingNote) = decision else {
            return tombstonedBookID
        }
        guard case let .note(payload) = envelope.payload else { return nil }

        let note =
            existingNote
            ?? {
                let inserted = LocalNote(
                    id: payload.id,
                    userBookID: payload.userBookID,
                    kind: NoteKindValue(rawValue: payload.kindRaw) ?? .unspecified
                )
                modelContext.insert(inserted)
                return inserted
            }()

        let contentChanged = existingNote == nil || note.content != payload.content
        let preservedContentUpdatedAt = note.contentUpdatedAt ?? note.updatedAt

        try reconcileSupersededLocalMedia(
            oldBlobID: note.audioBlobID,
            newBlobID: payload.audioBlobID,
            localPath: &note.localAudioPath
        )

        note.userBookID = payload.userBookID
        note.kindRaw = payload.kindRaw
        note.content = payload.content
        note.aiSummary = payload.aiSummary
        note.waveformPeaks = payload.waveformPeaks
        note.audioDurationSec = payload.audioDurationSec
        note.audioSizeBytes = payload.audioSizeBytes
        note.audioBlobID = payload.audioBlobID
        note.transcriptionStatusRaw = payload.transcriptionStatusRaw
        note.transcriptionError = payload.transcriptionError
        note.createdAt = payload.createdAt
        note.updatedAt = envelope.updatedAt
        if let remoteContentUpdatedAt = payload.contentUpdatedAt {
            note.contentUpdatedAt = remoteContentUpdatedAt
        } else if contentChanged {
            note.contentUpdatedAt = envelope.updatedAt
        } else {
            note.contentUpdatedAt = preservedContentUpdatedAt
        }
        note.deletedAt = nil
        note.recordVersion = max(note.recordVersion, Int64(record.version))
        note.syncSeq = max(note.syncSeq, record.syncSeq)
        return payload.userBookID
    }

    private func applyRemoteReflectionEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>,
        ignoredTombstonedNoteIDs: Set<String> = []
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchReflection(id: record.recordID),
            entityType: .reflection,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .reflection(payload) = envelope.payload else { return }

        let reflection =
            existing
            ?? {
                let inserted = LocalReflection(id: payload.id, userBookID: payload.userBookID)
                modelContext.insert(inserted)
                return inserted
            }()

        let tombstoned = try tombstonedNoteIDs(forBookID: payload.userBookID)
            .subtracting(ignoredTombstonedNoteIDs)
        let rawThemes = payload.themes ?? []
        let filteredThemes = filterThemes(rawThemes, tombstonedNoteIDs: tombstoned)
        let fingerprints = payload.sourceNoteFingerprints ?? [:]
        let usesStructuredThemes = payload.usesStructuredThemes ?? false
        let hasTombstonedRef =
            usesStructuredThemes
            && referencesTombstonedNote(
                themes: rawThemes,
                fingerprints: fingerprints,
                tombstonedNoteIDs: tombstoned
            )

        reflection.userBookID = payload.userBookID
        reflection.version = payload.version
        reflection.statusRaw = payload.statusRaw
        reflection.whatStayed = payload.whatStayed
        reflection.whereStuck = payload.whereStuck
        reflection.ahaMoments = payload.ahaMoments
        reflection.personalConnections = payload.personalConnections
        reflection.summaryShort = payload.summaryShort
        reflection.usesStructuredThemes = usesStructuredThemes
        reflection.themes = filteredThemes
        reflection.personalConnectionsAnswerID = payload.personalConnectionsAnswerID
        reflection.sourceNoteFingerprints = fingerprints
        reflection.generatedAt = payload.generatedAt
        reflection.stale = (payload.stale ?? false) || hasTombstonedRef
        reflection.updatedAt = envelope.updatedAt
        reflection.deletedAt = nil
        reflection.recordVersion = max(reflection.recordVersion, Int64(record.version))
        reflection.syncSeq = max(reflection.syncSeq, record.syncSeq)
    }

    func referencesTombstonedNote(
        themes: [ReflectionTheme],
        fingerprints: [String: String],
        tombstonedNoteIDs: Set<String>
    ) -> Bool {
        themes.contains { theme in
            theme.sourceNoteIDs.contains { tombstonedNoteIDs.contains($0) }
        } || fingerprints.keys.contains { tombstonedNoteIDs.contains($0) }
    }

    func tombstonedNoteIDs(forBookID bookID: String) throws(APIError) -> Set<String> {
        let targetBookID = bookID
        let placeholderBookID = LocalNote.tombstonePlaceholderBookID
        var descriptor = FetchDescriptor<LocalNote>(
            predicate: #Predicate {
                ($0.userBookID == targetBookID || $0.userBookID == placeholderBookID) && $0.deletedAt != nil
            }
        )
        descriptor.propertiesToFetch = [\.id]
        do {
            return Set(try modelContext.fetch(descriptor).map(\.id))
        } catch {
            throw .localStorageFailed("Could not fetch notes.")
        }
    }

    func filterThemes(
        _ themes: [ReflectionTheme],
        tombstonedNoteIDs: Set<String>,
        onlyCheckingDeletedNoteIDs deletedNoteIDs: Set<String>? = nil
    ) -> [ReflectionTheme] {
        themes.filter { theme in
            if let deletedNoteIDs, !theme.sourceNoteIDs.contains(where: { deletedNoteIDs.contains($0) }) {
                return true
            }
            guard !theme.sourceNoteIDs.isEmpty else { return true }
            return !theme.sourceNoteIDs.allSatisfy { tombstonedNoteIDs.contains($0) }
        }
    }

    func pruneReflectionThemesAfterNoteDeletions(
        bookIDs: Set<String>?,
        deletedNoteIDs: Set<String>,
        timestamp: Date,
        enqueueSync: Bool
    ) throws(APIError) {
        guard !deletedNoteIDs.isEmpty else { return }
        let descriptor: FetchDescriptor<LocalReflection>
        if let bookIDs {
            guard !bookIDs.isEmpty else { return }
            let targetBookIDs = Array(bookIDs)
            descriptor = FetchDescriptor<LocalReflection>(
                predicate: #Predicate {
                    targetBookIDs.contains($0.userBookID) && $0.deletedAt == nil && $0.usesStructuredThemes
                }
            )
        } else {
            descriptor = FetchDescriptor<LocalReflection>(
                predicate: #Predicate { $0.deletedAt == nil && $0.usesStructuredThemes }
            )
        }
        let activeReflections: [LocalReflection]
        do {
            activeReflections = try modelContext.fetch(descriptor)
        } catch {
            throw .localStorageFailed("Could not fetch reflections.")
        }
        guard !activeReflections.isEmpty else { return }

        var tombstonedByBookID: [String: Set<String>] = [:]
        for reflection in activeReflections {
            let existingThemes = reflection.themes
            var matchedDeletedNoteIDs: Set<String> = []
            for theme in existingThemes {
                for noteID in theme.sourceNoteIDs where deletedNoteIDs.contains(noteID) {
                    matchedDeletedNoteIDs.insert(noteID)
                }
            }
            if matchedDeletedNoteIDs.isEmpty {
                let referencesDeletedInFingerprints = reflection.sourceNoteFingerprints.keys.contains {
                    deletedNoteIDs.contains($0)
                }
                if referencesDeletedInFingerprints {
                    reflection.stale = true
                }
                continue
            }

            reflection.stale = true
            let tombstoned: Set<String>
            if let cached = tombstonedByBookID[reflection.userBookID] {
                tombstoned = cached
            } else {
                let fetched = try tombstonedNoteIDs(forBookID: reflection.userBookID).union(deletedNoteIDs)
                tombstonedByBookID[reflection.userBookID] = fetched
                tombstoned = fetched
            }

            let keptThemes = filterThemes(
                existingThemes,
                tombstonedNoteIDs: tombstoned,
                onlyCheckingDeletedNoteIDs: matchedDeletedNoteIDs
            )
            if keptThemes.count != existingThemes.count {
                reflection.themes = keptThemes
                if enqueueSync {
                    reflection.updatedAt = timestamp
                    try enqueueRecordUpsert(entityType: .reflection, recordID: reflection.id, timestamp: timestamp)
                }
            }
        }
    }

    private func applyRemoteActionEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchAction(id: record.recordID),
            entityType: .action,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .action(payload) = envelope.payload else { return }

        let action =
            existing
            ?? {
                let inserted = LocalReflectionAction(id: payload.id, userBookID: payload.userBookID, text: payload.text)
                modelContext.insert(inserted)
                return inserted
            }()

        action.userBookID = payload.userBookID
        action.reflectionID = payload.reflectionID
        action.text = payload.text
        action.isCompleted = payload.isCompleted
        action.completedAt = payload.completedAt
        action.isUserEdited = payload.isUserEdited
        action.confirmationStateRaw = payload.confirmationStateRaw
        action.sortOrder = payload.sortOrder
        action.updatedAt = envelope.updatedAt
        action.deletedAt = nil
        action.recordVersion = max(action.recordVersion, Int64(record.version))
        action.syncSeq = max(action.syncSeq, record.syncSeq)
    }

    private func applyRemoteReflectAnswerEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchReflectAnswer(id: record.recordID),
            entityType: .reflectAnswer,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .reflectAnswer(payload) = envelope.payload else {
            return
        }

        let answer =
            existing
            ?? {
                let inserted = LocalReflectAnswer(
                    id: payload.id,
                    userBookID: payload.userBookID,
                    question: payload.question,
                    answer: payload.answer
                )
                modelContext.insert(inserted)
                return inserted
            }()

        answer.userBookID = payload.userBookID
        answer.question = payload.question
        answer.answer = payload.answer
        answer.relatedNoteIDs = payload.relatedNoteIDs
        answer.answeredAt = payload.answeredAt
        answer.updatedAt = envelope.updatedAt
        answer.deletedAt = nil
        answer.recordVersion = max(answer.recordVersion, Int64(record.version))
        answer.syncSeq = max(answer.syncSeq, record.syncSeq)
    }

    private func applyRemoteQuoteEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchQuote(id: record.recordID),
            entityType: .quote,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .quote(payload) = envelope.payload else { return }

        let quote =
            existing
            ?? {
                let inserted = LocalQuote(id: payload.id, userBookID: payload.userBookID, text: payload.text)
                modelContext.insert(inserted)
                return inserted
            }()

        quote.userBookID = payload.userBookID
        quote.text = payload.text
        quote.location = payload.location
        quote.note = payload.note
        quote.createdAt = payload.createdAt
        quote.updatedAt = envelope.updatedAt
        quote.deletedAt = nil
        quote.recordVersion = max(quote.recordVersion, Int64(record.version))
        quote.syncSeq = max(quote.syncSeq, record.syncSeq)
    }

    private func applyRemoteAskNoteThreadEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let existing = try fetchAskNoteThread(id: record.recordID)
        let decision = try prepareRemoteMerge(
            existing: existing,
            entityType: .askNoteThread,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        ) { thread throws(APIError) in
            try cascadeDeleteAskNoteMessages(
                forThreadID: thread.id,
                deletedAt: thread.deletedAt,
                updatedAt: envelope.updatedAt
            )
        }
        if isTombstone, existing == nil {
            let effectiveDeletedAt = deletedAt ?? envelope.updatedAt
            let placeholder = LocalAskNoteThread(
                id: record.recordID,
                userBookID: "",
                title: "",
                createdAt: effectiveDeletedAt,
                updatedAt: envelope.updatedAt,
                deletedAt: effectiveDeletedAt,
                syncSeq: record.syncSeq,
                recordVersion: Int64(record.version)
            )
            modelContext.insert(placeholder)
            try cascadeDeleteAskNoteMessages(
                forThreadID: record.recordID,
                deletedAt: effectiveDeletedAt,
                updatedAt: envelope.updatedAt
            )
        }
        guard case let .apply(existingThread) = decision, case let .askNoteThread(payload) = envelope.payload else {
            return
        }

        let thread =
            existingThread
            ?? {
                let inserted = LocalAskNoteThread(
                    id: payload.id,
                    userBookID: payload.userBookID,
                    title: payload.title
                )
                modelContext.insert(inserted)
                return inserted
            }()

        thread.userBookID = payload.userBookID
        thread.title = payload.title
        thread.createdAt = payload.createdAt
        thread.updatedAt = envelope.updatedAt
        thread.deletedAt = nil
        thread.recordVersion = max(thread.recordVersion, Int64(record.version))
        thread.syncSeq = max(thread.syncSeq, record.syncSeq)
    }

    private func cascadeDeleteAskNoteMessages(
        forThreadID threadID: String,
        deletedAt: Date?,
        updatedAt: Date
    ) throws(APIError) {
        let cutoff = deletedAt ?? updatedAt
        for message in try fetchAskNoteMessages(forThreadID: threadID)
        where message.deletedAt == nil && message.updatedAt <= cutoff {
            message.deletedAt = cutoff
            message.updatedAt = max(message.updatedAt, updatedAt)
            try prunePendingOutbox(entityType: .askNoteMessage, entityID: message.id)
        }
    }

    private func applyRemoteAskNoteMessageEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchAskNoteMessage(id: record.recordID),
            entityType: .askNoteMessage,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .askNoteMessage(payload) = envelope.payload else {
            return
        }

        let message =
            existing
            ?? {
                let inserted = LocalAskNoteMessage(
                    id: payload.id,
                    userBookID: payload.userBookID,
                    threadID: payload.threadID,
                    role: ChatRoleValue(rawValue: payload.roleRaw) ?? .assistant,
                    text: payload.text
                )
                modelContext.insert(inserted)
                return inserted
            }()

        message.userBookID = payload.userBookID
        message.threadID = payload.threadID
        message.roleRaw = payload.roleRaw
        message.text = payload.text
        message.directQuotes = payload.directQuotes
        message.relatedNoteIDs = payload.relatedNoteIDs
        message.insufficientNotes = payload.insufficientNotes
        message.createdAt = payload.createdAt
        message.updatedAt = envelope.updatedAt
        if let threadID = payload.threadID, let parentThread = try fetchAskNoteThread(id: threadID) {
            if parentThread.userBookID.isEmpty {
                parentThread.userBookID = payload.userBookID
            }
            if let threadDeletedAt = parentThread.deletedAt, envelope.updatedAt <= threadDeletedAt {
                message.deletedAt = threadDeletedAt
            } else {
                message.deletedAt = nil
            }
        } else {
            message.deletedAt = nil
        }
        message.recordVersion = max(message.recordVersion, Int64(record.version))
        message.syncSeq = max(message.syncSeq, record.syncSeq)
    }

    private func applyRemoteInsightSnapshotEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let decision = try prepareRemoteMerge(
            existing: try fetchInsightSnapshot(id: record.recordID),
            entityType: .insightSnapshot,
            record: record,
            envelope: envelope,
            isTombstone: isTombstone,
            deletedAt: deletedAt,
            pendingEntityKeys: pendingEntityKeys
        )
        guard case let .apply(existing) = decision, case let .insightSnapshot(payload) = envelope.payload else {
            return
        }

        let snapshot =
            existing
            ?? {
                let inserted = LocalInsightSnapshot(
                    id: payload.id,
                    period: InsightsPeriodValue(rawValue: payload.periodRaw) ?? .unspecified,
                    status: InsightSnapshotStatusValue(rawValue: payload.statusRaw) ?? .unspecified
                )
                modelContext.insert(inserted)
                return inserted
            }()

        snapshot.periodRaw = payload.periodRaw
        snapshot.statusRaw = payload.statusRaw
        snapshot.keyInsight = payload.keyInsight
        snapshot.generatedAt = payload.generatedAt
        snapshot.updatedAt = envelope.updatedAt
        snapshot.deletedAt = nil
        snapshot.recordVersion = max(snapshot.recordVersion, Int64(record.version))
        snapshot.syncSeq = max(snapshot.syncSeq, record.syncSeq)
    }

    private func applyRemoteProfileEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        userID: String,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        guard case let .profile(payload) = envelope.payload else { return }

        let existing = try fetchLibraryProfile(for: userID)
        if let existing,
            shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record)
        {
            return
        }

        if let existing, pendingEntityKeys.contains(entityKey(.profile, id: userID)) {
            if existing.updatedAt > envelope.updatedAt {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .profile, entityID: userID)
        }

        let profile =
            existing
            ?? {
                let inserted = LocalReaderProfile(id: userID, displayName: payload.displayName)
                modelContext.insert(inserted)
                return inserted
            }()

        try reconcileSupersededLocalMedia(
            oldBlobID: profile.avatarBlobID,
            newBlobID: payload.avatarBlobID,
            localPath: &profile.avatarLocalPath
        )

        profile.displayName = payload.displayName
        profile.roleHeadline = payload.roleHeadline
        profile.bio = payload.bio
        profile.avatarBlobID = payload.avatarBlobID
        profile.focusSkillNames = payload.focusSkillNames
        profile.updatedAt = envelope.updatedAt
        profile.recordVersion = max(profile.recordVersion, Int64(record.version))
        profile.syncSeq = max(profile.syncSeq, record.syncSeq)
    }

    private func applyRemoteSkillEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?
    ) throws(APIError) {
        let existing = try fetchSkill(id: record.recordID)
        if let existing,
            shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record)
        {
            return
        }

        if isTombstone {
            guard let existing else { return }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            return
        }

        guard case let .skill(payload) = envelope.payload else { return }
        let skill =
            existing
            ?? {
                let inserted = LocalSkill(id: payload.id, name: payload.name)
                modelContext.insert(inserted)
                return inserted
            }()
        skill.name = payload.name
        skill.updatedAt = envelope.updatedAt
        skill.deletedAt = nil
        skill.recordVersion = max(skill.recordVersion, Int64(record.version))
        skill.syncSeq = max(skill.syncSeq, record.syncSeq)
    }

    // Updates only server-owned account metadata without touching E2EE reader identity fields.
    func upsertAccountMetadata(_ remote: ReaderProfile, entitlement: EntitlementInfo? = nil) throws(APIError) -> Bool {
        guard remote.updatedAt >= latestAccountUpdate else { return false }
        let profile: LocalReaderProfile
        if let existing = try fetchLibraryProfile(for: remote.id) {
            profile = existing
        } else {
            let inserted = LocalReaderProfile(id: remote.id, displayName: "")
            modelContext.insert(inserted)
            profile = inserted
        }

        profile.aiConsentAt = remote.aiConsentAt
        profile.voiceMinutesUsed = remote.quota.voiceMinutesUsed
        profile.voiceMinutesLimit = remote.quota.voiceMinutesLimit
        profile.reflectionsUsed = remote.quota.reflectionsUsed
        profile.reflectionsLimit = remote.quota.reflectionsLimit
        profile.insightsUsed = remote.quota.insightsUsed
        profile.insightsLimit = remote.quota.insightsLimit
        profile.periodResetsAt = remote.quota.periodResetsAt
        try upsertEntitlement(entitlement ?? remote.entitlement)
        latestAccountUpdate = remote.updatedAt
        return true
    }

    func upsertEntitlement(_ remote: EntitlementInfo) throws(APIError) {
        let entitlement =
            try fetchEntitlement()
            ?? {
                let inserted = LocalEntitlement()
                modelContext.insert(inserted)
                return inserted
            }()

        entitlement.tier = remote.tier
        entitlement.status = remote.status
        entitlement.expiresAt = remote.expiresAt
        entitlement.willRenew = remote.willRenew
        entitlement.updatedAt = remote.updatedAt
    }

    func recomputeBookNotesCount(bookID: String) throws(APIError) {
        guard let book = try fetchBook(id: bookID) else { return }
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalNote>(
            predicate: #Predicate { $0.userBookID == targetBookID && $0.deletedAt == nil }
        )
        do {
            book.notesCount = try modelContext.fetchCount(descriptor)
        } catch {
            throw .localStorageFailed("Could not recount active book notes.")
        }
    }

    func activePendingEntityKeys(excludingEntryIDs: Set<String>) throws(APIError) -> Set<String> {
        let pendingRaw = OutboxStatus.pending.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw }
        )
        do {
            let entries = try modelContext.fetch(descriptor)
            let filtered = entries.filter { !excludingEntryIDs.contains($0.id) }
            return Set(filtered.map { entityKey(for: $0) })
        } catch {
            throw .localStorageFailed("Could not inspect pending outbox keys.")
        }
    }

    func prunePendingOutbox(entityType: OutboxEntityType, entityID: String) throws(APIError) {
        let typeRaw = entityType.rawValue
        let descriptor: FetchDescriptor<LocalOutboxEntry>
        if entityType == .profile {
            descriptor = FetchDescriptor<LocalOutboxEntry>(
                predicate: #Predicate { $0.entityTypeRaw == typeRaw }
            )
        } else {
            let targetID = entityID
            descriptor = FetchDescriptor<LocalOutboxEntry>(
                predicate: #Predicate { $0.entityTypeRaw == typeRaw && $0.entityID == targetID }
            )
        }
        do {
            let matching = try modelContext.fetch(descriptor)
            for entry in matching where !inFlightOutboxEntryIDs.contains(entry.id) {
                modelContext.delete(entry)
            }
        } catch {
            throw .localStorageFailed("Could not prune superseded outbox entries.")
        }
    }

    private func shouldSkipStaleRemote(
        localSyncSeq: Int64,
        localVersion: Int64,
        remote: EncryptedRecordDTO
    ) -> Bool {
        if localVersion > 0 && Int64(remote.version) < localVersion {
            return true
        }
        if localSyncSeq > 0 && remote.syncSeq > 0 && remote.syncSeq < localSyncSeq {
            return true
        }
        return false
    }

    func fetchSyncState() throws(APIError) -> LocalSyncState? {
        let key = "sync"
        let descriptor = FetchDescriptor<LocalSyncState>(predicate: #Predicate { $0.singletonKey == key })
        do {
            return try modelContext.fetch(descriptor).first
        } catch {
            throw .localStorageFailed("Could not load sync cursor.")
        }
    }

    func fetchOrCreateSyncState() throws(APIError) -> LocalSyncState {
        if let existing = try fetchSyncState() {
            return existing
        }
        let created = LocalSyncState()
        modelContext.insert(created)
        return created
    }

    func fetchAllBooks() throws(APIError) -> [LocalBook] {
        do { return try modelContext.fetch(FetchDescriptor<LocalBook>()) } catch {
            throw .localStorageFailed("Could not fetch books.")
        }
    }

    func fetchBook(id: String) throws(APIError) -> LocalBook? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch book.")
        }
    }

    func fetchAllSkills() throws(APIError) -> [LocalSkill] {
        do { return try modelContext.fetch(FetchDescriptor<LocalSkill>()) } catch {
            throw .localStorageFailed("Could not fetch skills.")
        }
    }

    func fetchSkill(id: String) throws(APIError) -> LocalSkill? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalSkill>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch skill.")
        }
    }

    func fetchAllNotes() throws(APIError) -> [LocalNote] {
        do { return try modelContext.fetch(FetchDescriptor<LocalNote>()) } catch {
            throw .localStorageFailed("Could not fetch notes.")
        }
    }

    func fetchNote(id: String) throws(APIError) -> LocalNote? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch note.")
        }
    }

    func fetchNotes(forBookID bookID: String) throws(APIError) -> [LocalNote] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalNote>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch book notes.")
        }
    }

    func fetchAllQuotes() throws(APIError) -> [LocalQuote] {
        do { return try modelContext.fetch(FetchDescriptor<LocalQuote>()) } catch {
            throw .localStorageFailed("Could not fetch quotes.")
        }
    }

    func fetchQuote(id: String) throws(APIError) -> LocalQuote? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch quote.")
        }
    }

    func fetchQuotes(forBookID bookID: String) throws(APIError) -> [LocalQuote] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch book quotes.")
        }
    }

    func fetchAllAskNoteThreads() throws(APIError) -> [LocalAskNoteThread] {
        do { return try modelContext.fetch(FetchDescriptor<LocalAskNoteThread>()) } catch {
            throw .localStorageFailed("Could not fetch Ask My Notes chats.")
        }
    }

    func fetchAskNoteThread(id: String) throws(APIError) -> LocalAskNoteThread? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalAskNoteThread>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch Ask My Notes chat.")
        }
    }

    func fetchAskNoteThreads(forBookID bookID: String) throws(APIError) -> [LocalAskNoteThread] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalAskNoteThread>(
            predicate: #Predicate { $0.userBookID == targetBookID }
        )
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch book Ask My Notes chats.")
        }
    }

    func fetchAllAskNoteMessages() throws(APIError) -> [LocalAskNoteMessage] {
        do { return try modelContext.fetch(FetchDescriptor<LocalAskNoteMessage>()) } catch {
            throw .localStorageFailed("Could not fetch Ask My Notes history.")
        }
    }

    func fetchAskNoteMessage(id: String) throws(APIError) -> LocalAskNoteMessage? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalAskNoteMessage>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch Ask My Notes message.")
        }
    }

    func fetchAskNoteMessages(forBookID bookID: String) throws(APIError) -> [LocalAskNoteMessage] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalAskNoteMessage>(
            predicate: #Predicate { $0.userBookID == targetBookID }
        )
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch book Ask My Notes history.")
        }
    }

    func fetchAskNoteMessages(forThreadID threadID: String) throws(APIError) -> [LocalAskNoteMessage] {
        let targetThreadID = threadID
        let descriptor = FetchDescriptor<LocalAskNoteMessage>(
            predicate: #Predicate { $0.threadID == targetThreadID }
        )
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch chat messages.")
        }
    }

    func fetchAllReflections() throws(APIError) -> [LocalReflection] {
        do { return try modelContext.fetch(FetchDescriptor<LocalReflection>()) } catch {
            throw .localStorageFailed("Could not fetch reflections.")
        }
    }

    func fetchReflection(id: String) throws(APIError) -> LocalReflection? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReflection>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch reflection.")
        }
    }

    func fetchReflections(forBookID bookID: String) throws(APIError) -> [LocalReflection] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalReflection>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch reflections.")
        }
    }

    func fetchAllActions() throws(APIError) -> [LocalReflectionAction] {
        do { return try modelContext.fetch(FetchDescriptor<LocalReflectionAction>()) } catch {
            throw .localStorageFailed("Could not fetch actions.")
        }
    }

    func fetchAction(id: String) throws(APIError) -> LocalReflectionAction? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch action.")
        }
    }

    func fetchActions(forBookID bookID: String) throws(APIError) -> [LocalReflectionAction] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch { throw .localStorageFailed("Could not fetch actions.") }
    }

    func fetchAllReflectAnswers() throws(APIError) -> [LocalReflectAnswer] {
        do { return try modelContext.fetch(FetchDescriptor<LocalReflectAnswer>()) } catch {
            throw .localStorageFailed("Could not fetch reflect answers.")
        }
    }

    func fetchReflectAnswer(id: String) throws(APIError) -> LocalReflectAnswer? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReflectAnswer>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch reflect answer.")
        }
    }

    func fetchReflectAnswers(forBookID bookID: String) throws(APIError) -> [LocalReflectAnswer] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalReflectAnswer>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch {
            throw .localStorageFailed("Could not fetch reflect answers.")
        }
    }

    func fetchAllInsightSnapshots() throws(APIError) -> [LocalInsightSnapshot] {
        do { return try modelContext.fetch(FetchDescriptor<LocalInsightSnapshot>()) } catch {
            throw .localStorageFailed("Could not fetch insight snapshots.")
        }
    }

    func fetchInsightSnapshot(id: String) throws(APIError) -> LocalInsightSnapshot? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalInsightSnapshot>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch insight snapshot.")
        }
    }

    func fetchActiveInsightSnapshot(period: InsightsPeriodValue) throws(APIError) -> LocalInsightSnapshot? {
        let periodRaw = period.rawValue
        let descriptor = FetchDescriptor<LocalInsightSnapshot>(
            predicate: #Predicate { $0.periodRaw == periodRaw && $0.deletedAt == nil },
            sortBy: [SortDescriptor(\LocalInsightSnapshot.updatedAt, order: .reverse)]
        )
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch insight snapshot.")
        }
    }

    func fetchEntitlement() throws(APIError) -> LocalEntitlement? {
        let key = "current"
        let descriptor = FetchDescriptor<LocalEntitlement>(predicate: #Predicate { $0.singletonKey == key })
        do { return try modelContext.fetch(descriptor).first } catch {
            throw .localStorageFailed("Could not fetch entitlement.")
        }
    }
}
