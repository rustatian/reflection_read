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

            for (record, envelope) in decryptedRecords {
                if let touchedBookID = try applyDecryptedEnvelope(
                    envelope,
                    record: record,
                    userID: credentials.userID,
                    pendingEntityKeys: pendingKeys
                ) {
                    touchedNoteBookIDs.insert(touchedBookID)
                }
            }

            for bookID in touchedNoteBookIDs {
                try recomputeBookNotesCount(bookID: bookID)
            }
            if let profile = page.profile {
                try upsertAccountMetadata(profile)
                latestProfile = profile
            }
            if let entitlement = page.entitlement ?? page.profile?.entitlement {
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
        pendingEntityKeys: Set<String>
    ) throws(APIError) -> String? {
        guard let entityType = envelope.entityType else {
            Self.logger.notice("Skipping unknown encrypted entity type: \(envelope.entityTypeRaw, privacy: .public)")
            return nil
        }

        let isTombstone = record.deletedAt != nil || envelope.deletedAt != nil
        let effectiveDeletedAt = envelope.deletedAt ?? record.deletedAt

        switch entityType {
        case .book:
            try applyRemoteBookEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
            )
            return nil

        case .note:
            return try applyRemoteNoteEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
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

        case .reflection:
            try applyRemoteReflectionEnvelope(
                envelope,
                record: record,
                isTombstone: isTombstone,
                deletedAt: effectiveDeletedAt,
                pendingEntityKeys: pendingEntityKeys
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

    private func applyRemoteBookEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let key = entityKey(.book, id: record.recordID)
        let existing = try fetchBook(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        if isTombstone {
            guard let existing else { return }
            let coverBlobID = existing.customCoverBlobID
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            existing.coverURLString = nil
            existing.customCoverBlobID = nil
            var coverBlobInFlight = false
            if let coverBlobID, !coverBlobID.isEmpty {
                coverBlobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: coverBlobID))
                _ = try prunePendingBlobUploads(blobID: coverBlobID)
            }
            if !inFlightOutboxEntityKeys.contains(key),
               !coverBlobInFlight,
               let localCover = existing.customCoverLocalPath,
               !localCover.isEmpty {
                try? FileManager.default.removeItem(atPath: localCover)
                existing.customCoverLocalPath = nil
            }
            try prunePendingOutbox(entityType: .book, entityID: record.recordID)

            for note in try fetchNotes(forBookID: record.recordID) where note.deletedAt == nil {
                let audioBlobID = note.audioBlobID
                note.deletedAt = existing.deletedAt
                note.updatedAt = envelope.updatedAt
                note.audioBlobID = nil
                let noteKey = entityKey(.note, id: note.id)
                var audioBlobInFlight = false
                if let audioBlobID, !audioBlobID.isEmpty {
                    audioBlobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: audioBlobID))
                    _ = try prunePendingBlobUploads(blobID: audioBlobID)
                }
                if !inFlightOutboxEntityKeys.contains(noteKey),
                   !audioBlobInFlight,
                   let localAudio = note.localAudioPath,
                   !localAudio.isEmpty {
                    try? FileManager.default.removeItem(atPath: localAudio)
                    note.localAudioPath = nil
                }
                try prunePendingOutbox(entityType: .note, entityID: note.id)
            }
            for reflection in try fetchReflections(forBookID: record.recordID) where reflection.deletedAt == nil {
                reflection.deletedAt = existing.deletedAt
                reflection.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .reflection, entityID: reflection.id)
            }
            for action in try fetchActions(forBookID: record.recordID) where action.deletedAt == nil {
                action.deletedAt = existing.deletedAt
                action.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .action, entityID: action.id)
            }
            for quote in try fetchQuotes(forBookID: record.recordID) where quote.deletedAt == nil {
                quote.deletedAt = existing.deletedAt
                quote.updatedAt = envelope.updatedAt
                try prunePendingOutbox(entityType: .quote, entityID: quote.id)
            }
            return
        }

        guard case let .book(payload) = envelope.payload else { return }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .book, entityID: record.recordID)
        }

        let book = existing ?? {
            let inserted = LocalBook(id: payload.id, title: payload.title, author: payload.author)
            modelContext.insert(inserted)
            return inserted
        }()

        if book.customCoverBlobID != payload.customCoverBlobID,
           let oldLocalCover = book.customCoverLocalPath,
           !oldLocalCover.isEmpty {
            try? FileManager.default.removeItem(atPath: oldLocalCover)
            book.customCoverLocalPath = nil
        }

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
        try recomputeBookNotesCount(bookID: book.id)
    }

    private func applyRemoteNoteEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) -> String? {
        let key = entityKey(.note, id: record.recordID)
        let existing = try fetchNote(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return nil
        }

        if isTombstone {
            guard let existing else { return nil }
            let bookID = existing.userBookID
            let audioBlobID = existing.audioBlobID
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            existing.audioBlobID = nil
            var audioBlobInFlight = false
            if let audioBlobID, !audioBlobID.isEmpty {
                audioBlobInFlight = inFlightOutboxEntityKeys.contains(entityKey(.blob, id: audioBlobID))
                _ = try prunePendingBlobUploads(blobID: audioBlobID)
            }
            if !inFlightOutboxEntityKeys.contains(key),
               !audioBlobInFlight,
               let localAudio = existing.localAudioPath,
               !localAudio.isEmpty {
                try? FileManager.default.removeItem(atPath: localAudio)
                existing.localAudioPath = nil
            }
            try prunePendingOutbox(entityType: .note, entityID: record.recordID)
            return bookID
        }

        guard case let .note(payload) = envelope.payload else { return nil }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return nil
            }
            try prunePendingOutbox(entityType: .note, entityID: record.recordID)
        }

        let note = existing ?? {
            let inserted = LocalNote(
                id: payload.id,
                userBookID: payload.userBookID,
                kind: NoteKindValue(rawValue: payload.kindRaw) ?? .unspecified
            )
            modelContext.insert(inserted)
            return inserted
        }()

        let contentChanged = existing == nil || note.content != payload.content
        let preservedContentUpdatedAt = note.contentUpdatedAt ?? note.updatedAt

        if note.audioBlobID != payload.audioBlobID,
           let oldLocalAudio = note.localAudioPath,
           !oldLocalAudio.isEmpty {
            try? FileManager.default.removeItem(atPath: oldLocalAudio)
            note.localAudioPath = nil
        }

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
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let key = entityKey(.reflection, id: record.recordID)
        let existing = try fetchReflection(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        if isTombstone {
            guard let existing else { return }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            try prunePendingOutbox(entityType: .reflection, entityID: record.recordID)
            return
        }

        guard case let .reflection(payload) = envelope.payload else { return }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .reflection, entityID: record.recordID)
        }

        let reflection = existing ?? {
            let inserted = LocalReflection(id: payload.id, userBookID: payload.userBookID)
            modelContext.insert(inserted)
            return inserted
        }()

        reflection.userBookID = payload.userBookID
        reflection.version = payload.version
        reflection.statusRaw = payload.statusRaw
        reflection.whatStayed = payload.whatStayed
        reflection.whereStuck = payload.whereStuck
        reflection.ahaMoments = payload.ahaMoments
        reflection.personalConnections = payload.personalConnections
        reflection.summaryShort = payload.summaryShort
        reflection.generatedAt = payload.generatedAt
        reflection.stale = false
        reflection.updatedAt = envelope.updatedAt
        reflection.deletedAt = nil
        reflection.recordVersion = max(reflection.recordVersion, Int64(record.version))
        reflection.syncSeq = max(reflection.syncSeq, record.syncSeq)
    }

    private func applyRemoteActionEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let key = entityKey(.action, id: record.recordID)
        let existing = try fetchAction(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        if isTombstone {
            guard let existing else { return }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            try prunePendingOutbox(entityType: .action, entityID: record.recordID)
            return
        }

        guard case let .action(payload) = envelope.payload else { return }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .action, entityID: record.recordID)
        }

        let action = existing ?? {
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
        action.sortOrder = payload.sortOrder
        action.updatedAt = envelope.updatedAt
        action.deletedAt = nil
        action.recordVersion = max(action.recordVersion, Int64(record.version))
        action.syncSeq = max(action.syncSeq, record.syncSeq)
    }

    private func applyRemoteQuoteEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let key = entityKey(.quote, id: record.recordID)
        let existing = try fetchQuote(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        if isTombstone {
            guard let existing else { return }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            try prunePendingOutbox(entityType: .quote, entityID: record.recordID)
            return
        }

        guard case let .quote(payload) = envelope.payload else { return }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .quote, entityID: record.recordID)
        }

        let quote = existing ?? {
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

    private func applyRemoteInsightSnapshotEnvelope(
        _ envelope: EncryptedRecordEnvelope,
        record: EncryptedRecordDTO,
        isTombstone: Bool,
        deletedAt: Date?,
        pendingEntityKeys: Set<String>
    ) throws(APIError) {
        let key = entityKey(.insightSnapshot, id: record.recordID)
        let existing = try fetchInsightSnapshot(id: record.recordID)

        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        if isTombstone {
            guard let existing else { return }
            existing.deletedAt = deletedAt ?? envelope.updatedAt
            existing.updatedAt = envelope.updatedAt
            existing.recordVersion = max(existing.recordVersion, Int64(record.version))
            existing.syncSeq = max(existing.syncSeq, record.syncSeq)
            try prunePendingOutbox(entityType: .insightSnapshot, entityID: record.recordID)
            return
        }

        guard case let .insightSnapshot(payload) = envelope.payload else { return }

        if let existing, pendingEntityKeys.contains(key) {
            let localWins = existing.deletedAt != nil ? existing.updatedAt >= envelope.updatedAt : existing.updatedAt > envelope.updatedAt
            if localWins {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .insightSnapshot, entityID: record.recordID)
        }

        let snapshot = existing ?? {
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

        let existing = try fetchProfileOrFirst(id: userID)
        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
            return
        }

        let profileKey = entityKey(.profile, id: userID)
        let legacyKey = entityKey(.profile, id: "me")
        let hasPending = pendingEntityKeys.contains(profileKey) || pendingEntityKeys.contains(legacyKey)
        if let existing, hasPending {
            if existing.updatedAt > envelope.updatedAt {
                existing.recordVersion = max(existing.recordVersion, Int64(record.version))
                existing.syncSeq = max(existing.syncSeq, record.syncSeq)
                return
            }
            try prunePendingOutbox(entityType: .profile, entityID: userID)
            try prunePendingOutbox(entityType: .profile, entityID: "me")
        }

        let profile = existing ?? {
            let inserted = LocalReaderProfile(id: userID, displayName: payload.displayName)
            modelContext.insert(inserted)
            return inserted
        }()

        if profile.avatarBlobID != payload.avatarBlobID,
           let oldAvatarPath = profile.avatarLocalPath,
           !oldAvatarPath.isEmpty {
            try? FileManager.default.removeItem(atPath: oldAvatarPath)
            profile.avatarLocalPath = nil
        }

        profile.id = userID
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
        if let existing, shouldSkipStaleRemote(localSyncSeq: existing.syncSeq, localVersion: existing.recordVersion, remote: record) {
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
        let skill = existing ?? {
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
    func upsertAccountMetadata(_ remote: ReaderProfile) throws(APIError) {
        let profile: LocalReaderProfile
        if let existing = try fetchProfileOrFirst(id: remote.id) {
            profile = existing
        } else {
            let inserted = LocalReaderProfile(id: remote.id, displayName: "")
            modelContext.insert(inserted)
            profile = inserted
        }

        profile.id = remote.id
        profile.aiConsentAt = remote.aiConsentAt
        profile.voiceMinutesUsed = remote.quota.voiceMinutesUsed
        profile.voiceMinutesLimit = remote.quota.voiceMinutesLimit
        profile.reflectionsUsed = remote.quota.reflectionsUsed
        profile.reflectionsLimit = remote.quota.reflectionsLimit
        profile.insightsUsed = remote.quota.insightsUsed
        profile.insightsLimit = remote.quota.insightsLimit
        profile.periodResetsAt = remote.quota.periodResetsAt
    }

    func upsertEntitlement(_ remote: EntitlementInfo) throws(APIError) {
        let entitlement = try fetchEntitlement() ?? {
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
        let targetID = entityID
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.entityTypeRaw == typeRaw && $0.entityID == targetID }
        )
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
        do { return try modelContext.fetch(FetchDescriptor<LocalBook>()) } catch { throw .localStorageFailed("Could not fetch books.") }
    }

    func fetchBook(id: String) throws(APIError) -> LocalBook? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch book.") }
    }

    func fetchAllSkills() throws(APIError) -> [LocalSkill] {
        do { return try modelContext.fetch(FetchDescriptor<LocalSkill>()) } catch { throw .localStorageFailed("Could not fetch skills.") }
    }

    func fetchSkill(id: String) throws(APIError) -> LocalSkill? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalSkill>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch skill.") }
    }

    func fetchAllNotes() throws(APIError) -> [LocalNote] {
        do { return try modelContext.fetch(FetchDescriptor<LocalNote>()) } catch { throw .localStorageFailed("Could not fetch notes.") }
    }

    func fetchNote(id: String) throws(APIError) -> LocalNote? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalNote>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch note.") }
    }

    func fetchNotes(forBookID bookID: String) throws(APIError) -> [LocalNote] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalNote>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch { throw .localStorageFailed("Could not fetch book notes.") }
    }

    func fetchAllQuotes() throws(APIError) -> [LocalQuote] {
        do { return try modelContext.fetch(FetchDescriptor<LocalQuote>()) } catch { throw .localStorageFailed("Could not fetch quotes.") }
    }

    func fetchQuote(id: String) throws(APIError) -> LocalQuote? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch quote.") }
    }

    func fetchQuotes(forBookID bookID: String) throws(APIError) -> [LocalQuote] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalQuote>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch { throw .localStorageFailed("Could not fetch book quotes.") }
    }

    func fetchAllReflections() throws(APIError) -> [LocalReflection] {
        do { return try modelContext.fetch(FetchDescriptor<LocalReflection>()) } catch { throw .localStorageFailed("Could not fetch reflections.") }
    }

    func fetchReflection(id: String) throws(APIError) -> LocalReflection? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReflection>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch reflection.") }
    }

    func fetchReflections(forBookID bookID: String) throws(APIError) -> [LocalReflection] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalReflection>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch { throw .localStorageFailed("Could not fetch reflections.") }
    }

    func fetchAllActions() throws(APIError) -> [LocalReflectionAction] {
        do { return try modelContext.fetch(FetchDescriptor<LocalReflectionAction>()) } catch { throw .localStorageFailed("Could not fetch actions.") }
    }

    func fetchAction(id: String) throws(APIError) -> LocalReflectionAction? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch action.") }
    }

    func fetchActions(forBookID bookID: String) throws(APIError) -> [LocalReflectionAction] {
        let targetBookID = bookID
        let descriptor = FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.userBookID == targetBookID })
        do { return try modelContext.fetch(descriptor) } catch { throw .localStorageFailed("Could not fetch actions.") }
    }

    func fetchAllInsightSnapshots() throws(APIError) -> [LocalInsightSnapshot] {
        do { return try modelContext.fetch(FetchDescriptor<LocalInsightSnapshot>()) } catch { throw .localStorageFailed("Could not fetch insight snapshots.") }
    }

    func fetchInsightSnapshot(id: String) throws(APIError) -> LocalInsightSnapshot? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalInsightSnapshot>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch insight snapshot.") }
    }

    func fetchActiveInsightSnapshot(period: InsightsPeriodValue) throws(APIError) -> LocalInsightSnapshot? {
        let periodRaw = period.rawValue
        let descriptor = FetchDescriptor<LocalInsightSnapshot>(
            predicate: #Predicate { $0.periodRaw == periodRaw && $0.deletedAt == nil },
            sortBy: [SortDescriptor(\LocalInsightSnapshot.updatedAt, order: .reverse)]
        )
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch insight snapshot.") }
    }

    func fetchProfile(id: String) throws(APIError) -> LocalReaderProfile? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalReaderProfile>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch profile.") }
    }

    func fetchFirstProfile() throws(APIError) -> LocalReaderProfile? {
        do { return try modelContext.fetch(FetchDescriptor<LocalReaderProfile>()).first } catch {
            throw .localStorageFailed("Could not fetch profile.")
        }
    }

    func fetchProfileOrFirst(id: String) throws(APIError) -> LocalReaderProfile? {
        if let matched = try fetchProfile(id: id) {
            return matched
        }
        return try fetchFirstProfile()
    }

    func fetchEntitlement() throws(APIError) -> LocalEntitlement? {
        let key = "current"
        let descriptor = FetchDescriptor<LocalEntitlement>(predicate: #Predicate { $0.singletonKey == key })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch entitlement.") }
    }
}
