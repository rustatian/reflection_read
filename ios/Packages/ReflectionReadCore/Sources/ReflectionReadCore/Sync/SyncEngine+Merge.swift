import Foundation
import SwiftData

extension SyncEngine {
    func pullDeltas(
        apiClient: any APIClientProtocol,
        generation: UInt64
    ) async throws(APIError) -> (pages: Int, finalCursor: Int64, latestProfile: ReaderProfile?) {
        var cursor = try currentCursor()
        var pagesPulled = 0
        var latestProfile: ReaderProfile?

        while true {
            try ensureActiveGeneration(generation)
            let page = try await apiClient.pullDelta(cursor: cursor, limit: 200)
            try ensureActiveGeneration(generation)

            let pendingKeys = try activePendingEntityKeys(excludingEntryID: nil)
            var touchedNoteBookIDs: Set<String> = []

            for book in page.books {
                try applyRemoteBook(book, pendingEntityKeys: pendingKeys)
            }
            for skill in page.skills {
                try applyRemoteSkill(skill)
            }
            for note in page.notes {
                try applyRemoteNote(note, pendingEntityKeys: pendingKeys)
                touchedNoteBookIDs.insert(note.userBookID)
            }
            for reflection in page.reflections {
                try applyRemoteReflection(reflection)
            }
            for action in page.actions {
                try applyRemoteAction(action, pendingEntityKeys: pendingKeys)
            }
            for snapshot in page.insightSnapshots {
                try applyRemoteInsightSnapshot(snapshot)
            }
            for bookID in touchedNoteBookIDs {
                try recomputeBookNotesCount(bookID: bookID)
            }
            if let profile = page.profile {
                try upsertProfile(profile, pendingEntityKeys: pendingKeys)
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

            if !page.hasMore || page.nextCursor <= 0 {
                break
            }
        }

        return (pagesPulled, cursor, latestProfile)
    }

    func applyRemoteBook(
        _ remote: UserBookDTO,
        pendingEntityKeys: Set<String>,
        isOutboxResponse: Bool = false
    ) throws(APIError) {
        let key = entityKey(.book, id: remote.id)
        let existing = try fetchBook(id: remote.id)

        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }

        if remote.deletedAt != nil {
            let book = existing ?? {
                let inserted = LocalBook(id: remote.id, title: remote.title, author: remote.author)
                modelContext.insert(inserted)
                return inserted
            }()
            book.deletedAt = remote.deletedAt
            book.updatedAt = remote.updatedAt
            book.syncSeq = remote.syncSeq
            book.coverURLString = nil
            if inFlightOutboxEntityKey != key, let localCover = book.customCoverLocalPath, !localCover.isEmpty {
                try? FileManager.default.removeItem(atPath: localCover)
                book.customCoverLocalPath = nil
            }
            try prunePendingOutbox(entityType: .book, entityID: remote.id)

            for note in try fetchNotes(forBookID: remote.id) where note.deletedAt == nil {
                note.deletedAt = remote.deletedAt
                note.updatedAt = remote.updatedAt
                let noteKey = entityKey(.note, id: note.id)
                if inFlightOutboxEntityKey != noteKey, let localAudio = note.localAudioPath, !localAudio.isEmpty {
                    try? FileManager.default.removeItem(atPath: localAudio)
                    note.localAudioPath = nil
                }
                try prunePendingOutbox(entityType: .note, entityID: note.id)
            }
            for reflection in try fetchReflections(forBookID: remote.id) where reflection.deletedAt == nil {
                reflection.deletedAt = remote.deletedAt
                reflection.updatedAt = remote.updatedAt
            }
            for action in try fetchActions(forBookID: remote.id) where action.deletedAt == nil {
                action.deletedAt = remote.deletedAt
                action.updatedAt = remote.updatedAt
                try prunePendingOutbox(entityType: .action, entityID: action.id)
            }
            return
        }

        if isOutboxResponse, let existing, pendingEntityKeys.contains(key) || existing.deletedAt != nil {
            existing.syncSeq = max(existing.syncSeq, remote.syncSeq)
            return
        }

        if let existing, pendingEntityKeys.contains(key) {
            if existing.updatedAt > remote.updatedAt || remote.syncSeq <= existing.syncSeq {
                return
            }
            try prunePendingOutbox(entityType: .book, entityID: remote.id)
        }

        let book = existing ?? {
            let inserted = LocalBook(id: remote.id, title: remote.title, author: remote.author)
            modelContext.insert(inserted)
            return inserted
        }()

        book.catalogBookID = remote.catalogBookID
        book.title = remote.title
        book.author = remote.author
        book.publishedYear = remote.publishedYear
        book.pageCount = remote.pageCount
        book.currentPage = remote.currentPage
        book.progressPercent = remote.progressPercent
        book.status = remote.status
        book.coverURLString = remote.coverURL?.absoluteString
        book.skillNames = remote.skills.filter { $0.deletedAt == nil }.map(\.name)
        book.notesCount = remote.notesCount
        book.startedAt = remote.startedAt
        book.finishedAt = remote.finishedAt
        book.createdAt = remote.createdAt
        book.updatedAt = remote.updatedAt
        book.deletedAt = remote.deletedAt
        book.syncSeq = remote.syncSeq
    }

    func applyRemoteSkill(_ remote: UserSkillInfo) throws(APIError) {
        let existing = try fetchSkill(id: remote.id)
        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }
        let skill = existing ?? {
            let inserted = LocalSkill(id: remote.id, name: remote.name)
            modelContext.insert(inserted)
            return inserted
        }()
        skill.name = remote.name
        skill.updatedAt = remote.updatedAt
        skill.deletedAt = remote.deletedAt
        skill.syncSeq = remote.syncSeq
    }

    func applyRemoteNote(
        _ remote: NoteDTO,
        pendingEntityKeys: Set<String>,
        isOutboxResponse: Bool = false
    ) throws(APIError) {
        let key = entityKey(.note, id: remote.id)
        let existing = try fetchNote(id: remote.id)

        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }

        if remote.deletedAt != nil {
            let note = existing ?? {
                let inserted = LocalNote(id: remote.id, userBookID: remote.userBookID, kind: remote.kind)
                modelContext.insert(inserted)
                return inserted
            }()
            note.deletedAt = remote.deletedAt
            note.updatedAt = remote.updatedAt
            note.syncSeq = remote.syncSeq
            if inFlightOutboxEntityKey != key, let localAudio = note.localAudioPath, !localAudio.isEmpty {
                try? FileManager.default.removeItem(atPath: localAudio)
                note.localAudioPath = nil
            }
            try prunePendingOutbox(entityType: .note, entityID: remote.id)
            return
        }

        if isOutboxResponse, let existing, pendingEntityKeys.contains(key) || existing.deletedAt != nil {
            existing.syncSeq = max(existing.syncSeq, remote.syncSeq)
            return
        }

        if let existing, pendingEntityKeys.contains(key) {
            if existing.updatedAt > remote.updatedAt || remote.syncSeq <= existing.syncSeq {
                return
            }
            try prunePendingOutbox(entityType: .note, entityID: remote.id)
        }

        let note = existing ?? {
            let inserted = LocalNote(id: remote.id, userBookID: remote.userBookID, kind: remote.kind)
            modelContext.insert(inserted)
            return inserted
        }()

        note.userBookID = remote.userBookID
        note.kind = remote.kind
        note.content = remote.content
        note.waveformPeaks = remote.waveformPeaks
        note.audioDurationSec = remote.audioDurationSec
        note.audioSizeBytes = remote.audioSizeBytes
        note.transcriptionStatus = remote.transcriptionStatus
        note.transcriptionError = remote.transcriptionError
        note.createdAt = remote.createdAt
        note.updatedAt = remote.updatedAt
        note.deletedAt = remote.deletedAt
        note.syncSeq = remote.syncSeq
    }

    func applyRemoteReflection(_ remote: ReflectionDTO) throws(APIError) {
        let existing = try fetchReflection(id: remote.id)
        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }
        let reflection = existing ?? {
            let inserted = LocalReflection(id: remote.id, userBookID: remote.userBookID)
            modelContext.insert(inserted)
            return inserted
        }()

        reflection.userBookID = remote.userBookID
        reflection.version = remote.version
        reflection.status = remote.status
        reflection.whatStayed = remote.whatStayed
        reflection.whereStuck = remote.whereStuck
        reflection.ahaMoments = remote.ahaMoments
        reflection.personalConnections = remote.personalConnections
        reflection.summaryShort = remote.summaryShort
        reflection.sourceNotesWatermark = remote.sourceNotesWatermark
        reflection.generatedAt = remote.generatedAt
        reflection.stale = remote.stale
        reflection.updatedAt = remote.updatedAt
        reflection.deletedAt = remote.deletedAt
        reflection.syncSeq = remote.syncSeq
    }

    func applyRemoteAction(
        _ remote: ReflectionActionDTO,
        pendingEntityKeys: Set<String>,
        isOutboxResponse: Bool = false
    ) throws(APIError) {
        let key = entityKey(.action, id: remote.id)
        let existing = try fetchAction(id: remote.id)

        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }

        if remote.deletedAt != nil {
            let action = existing ?? {
                let inserted = LocalReflectionAction(id: remote.id, userBookID: remote.userBookID, text: remote.text)
                modelContext.insert(inserted)
                return inserted
            }()
            action.deletedAt = remote.deletedAt
            action.updatedAt = remote.updatedAt
            action.syncSeq = remote.syncSeq
            try prunePendingOutbox(entityType: .action, entityID: remote.id)
            return
        }

        if isOutboxResponse, let existing, pendingEntityKeys.contains(key) || existing.deletedAt != nil {
            existing.syncSeq = max(existing.syncSeq, remote.syncSeq)
            return
        }

        if let existing, pendingEntityKeys.contains(key) {
            if existing.updatedAt > remote.updatedAt || remote.syncSeq <= existing.syncSeq {
                return
            }
            try prunePendingOutbox(entityType: .action, entityID: remote.id)
        }

        let action = existing ?? {
            let inserted = LocalReflectionAction(id: remote.id, userBookID: remote.userBookID, text: remote.text)
            modelContext.insert(inserted)
            return inserted
        }()

        action.userBookID = remote.userBookID
        action.reflectionID = remote.reflectionID
        action.text = remote.text
        action.isCompleted = remote.isCompleted
        action.completedAt = remote.completedAt
        action.isUserEdited = remote.isUserEdited
        action.sortOrder = remote.sortOrder
        action.updatedAt = remote.updatedAt
        action.deletedAt = remote.deletedAt
        action.syncSeq = remote.syncSeq
    }

    func applyRemoteInsightSnapshot(_ remote: InsightSnapshotDTO) throws(APIError) {
        let existing = try fetchInsightSnapshot(id: remote.id)
        if let existing, existing.syncSeq > 0, remote.syncSeq < existing.syncSeq {
            return
        }
        let snapshot = existing ?? {
            let inserted = LocalInsightSnapshot(id: remote.id, period: remote.period, status: remote.status)
            modelContext.insert(inserted)
            return inserted
        }()
        snapshot.period = remote.period
        snapshot.status = remote.status
        snapshot.keyInsight = remote.keyInsight
        snapshot.generatedAt = remote.generatedAt
        snapshot.updatedAt = remote.updatedAt
        snapshot.deletedAt = remote.deletedAt
        snapshot.syncSeq = remote.syncSeq
    }

    func upsertProfile(
        _ remote: ReaderProfile,
        pendingEntityKeys: Set<String>,
        isOutboxResponse: Bool = false
    ) throws(APIError) {
        let profileKey = entityKey(.profile, id: "me")
        let existing: LocalReaderProfile?
        if let matched = try fetchProfile(id: remote.id) {
            existing = matched
        } else {
            existing = try fetchFirstProfile()
        }
        let keepLocalEditableFields: Bool
        if let existing, pendingEntityKeys.contains(profileKey), isOutboxResponse || existing.updatedAt > remote.updatedAt {
            keepLocalEditableFields = true
        } else {
            keepLocalEditableFields = false
            if existing != nil && pendingEntityKeys.contains(profileKey) {
                try prunePendingOutbox(entityType: .profile, entityID: "me")
            }
        }

        let profile = existing ?? {
            let inserted = LocalReaderProfile(id: remote.id, displayName: remote.displayName)
            modelContext.insert(inserted)
            return inserted
        }()

        profile.id = remote.id
        if !keepLocalEditableFields {
            profile.displayName = remote.displayName
            profile.roleHeadline = remote.roleHeadline
            profile.bio = remote.bio
            profile.focusSkillNames = remote.focusSkills.filter { $0.deletedAt == nil }.map(\.name)
            profile.updatedAt = remote.updatedAt
        }
        // Server-owned URLs, consent timestamp, and quota are always authoritative.
        profile.avatarURLString = remote.avatarURL?.absoluteString
        profile.aiConsentAt = remote.aiConsentAt
        profile.voiceMinutesUsed = remote.quota.voiceMinutesUsed
        profile.voiceMinutesLimit = remote.quota.voiceMinutesLimit
        profile.reflectionsUsed = remote.quota.reflectionsUsed
        profile.reflectionsLimit = remote.quota.reflectionsLimit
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

    func activePendingEntityKeys(excludingEntryID: String?) throws(APIError) -> Set<String> {
        let pendingRaw = OutboxStatus.pending.rawValue
        let awaitingRaw = OutboxStatus.awaitingConsent.rawValue
        let descriptor = FetchDescriptor<LocalOutboxEntry>(
            predicate: #Predicate { $0.statusRaw == pendingRaw || $0.statusRaw == awaitingRaw }
        )
        do {
            let entries = try modelContext.fetch(descriptor)
            let filtered = entries.filter { $0.id != excludingEntryID }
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
            for entry in matching where entry.id != inFlightOutboxEntryID {
                modelContext.delete(entry)
            }
        } catch {
            throw .localStorageFailed("Could not prune superseded outbox entries.")
        }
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

    func fetchBook(id: String) throws(APIError) -> LocalBook? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalBook>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch book.") }
    }

    func fetchSkill(id: String) throws(APIError) -> LocalSkill? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalSkill>(predicate: #Predicate { $0.id == targetID })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch skill.") }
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

    func fetchInsightSnapshot(id: String) throws(APIError) -> LocalInsightSnapshot? {
        let targetID = id
        let descriptor = FetchDescriptor<LocalInsightSnapshot>(predicate: #Predicate { $0.id == targetID })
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

    func fetchEntitlement() throws(APIError) -> LocalEntitlement? {
        let key = "current"
        let descriptor = FetchDescriptor<LocalEntitlement>(predicate: #Predicate { $0.singletonKey == key })
        do { return try modelContext.fetch(descriptor).first } catch { throw .localStorageFailed("Could not fetch entitlement.") }
    }
}
