import Foundation
import SwiftData
import Testing
@testable import ReflectionReadCore

struct SwiftDataMigrationTests {
    @Test
    func migratesPersistedV1StoreToV4WithE2EEDefaults() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v1-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)

        // Seed an on-disk SQLite store with the exact pre-E2EE V1 schema (1.0.0).
        do {
            let v1Schema = Schema(versionedSchema: ReflectionReadSchemaV1.self)
            let v1Config = ModelConfiguration(schema: v1Schema, url: storeURL, cloudKitDatabase: .none)
            let v1Container = try ModelContainer(for: v1Schema, configurations: [v1Config])
            let v1Context = ModelContext(v1Container)

            v1Context.insert(
                ReflectionReadSchemaV1.LocalBook(
                    id: "01950000-0000-7000-8000-000000000101",
                    title: "Deep Work",
                    author: "Cal Newport",
                    pageCount: 296,
                    currentPage: 120,
                    progressPercent: 41,
                    statusRaw: ReadingStatusValue.reading.rawValue,
                    skillNames: ["Focus"],
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 7
                )
            )
            v1Context.insert(
                ReflectionReadSchemaV1.LocalNote(
                    id: "01950000-0000-7000-8000-000000000102",
                    userBookID: "01950000-0000-7000-8000-000000000101",
                    kindRaw: NoteKindValue.voice.rawValue,
                    content: "Eliminate shallow work.",
                    audioDurationSec: 18,
                    transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 8
                )
            )
            v1Context.insert(
                ReflectionReadSchemaV1.LocalReaderProfile(
                    id: "01950000-0000-7000-8000-000000000001",
                    displayName: "Valery",
                    roleHeadline: "Engineer",
                    bio: "Reads non-fiction",
                    avatarURLString: "https://legacy.example/avatar.jpg",
                    focusSkillNames: ["Focus"],
                    updatedAt: fixedDate
                )
            )
            v1Context.insert(LocalSyncState(cursor: 42, nextOutboxSequence: 3, lastSyncedAt: fixedDate))
            try v1Context.save()
        }

        // Re-open the same SQLite file using the latest V6 container and migration plan.
        let migratedContainer = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let migratedContext = ModelContext(migratedContainer)

        let books = try migratedContext.fetch(FetchDescriptor<LocalBook>())
        #expect(books.count == 1)
        let book = try #require(books.first)
        #expect(book.title == "Deep Work")
        #expect(book.syncSeq == 7)
        #expect(book.recordVersion == 0)
        #expect(book.customCoverBlobID == nil)

        let notes = try migratedContext.fetch(FetchDescriptor<LocalNote>())
        #expect(notes.count == 1)
        let note = try #require(notes.first)
        #expect(note.content == "Eliminate shallow work.")
        #expect(note.aiSummary == nil)
        #expect(note.recordVersion == 0)
        #expect(note.audioBlobID == nil)

        let profiles = try migratedContext.fetch(FetchDescriptor<LocalReaderProfile>())
        #expect(profiles.count == 1)
        let profile = try #require(profiles.first)
        #expect(profile.displayName == "Valery")
        #expect(profile.roleHeadline == "Engineer")
        #expect(profile.avatarBlobID == nil)
        #expect(profile.avatarLocalPath == nil)
        #expect(profile.insightsUsed == 0)
        #expect(profile.insightsLimit == 2)
        #expect(profile.syncSeq == 0)
        #expect(profile.recordVersion == 0)

        let syncStates = try migratedContext.fetch(FetchDescriptor<LocalSyncState>())
        #expect(syncStates.first?.cursor == 42)
    }

    @Test
    func migratesPersistedV2StoreToV4WithDefaultNilAISummary() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v2-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_790_000_000)

        do {
            let v2Schema = Schema(versionedSchema: ReflectionReadSchemaV2.self)
            let v2Config = ModelConfiguration(schema: v2Schema, url: storeURL, cloudKitDatabase: .none)
            let v2Container = try ModelContainer(for: v2Schema, configurations: [v2Config])
            let v2Context = ModelContext(v2Container)

            v2Context.insert(
                LocalBook(
                    id: "01950000-0000-7000-8000-000000000201",
                    title: "Give and Take",
                    author: "Adam Grant",
                    status: .reading,
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 12,
                    recordVersion: 2
                )
            )
            v2Context.insert(
                ReflectionReadSchemaV2.LocalNote(
                    id: "01950000-0000-7000-8000-000000000202",
                    userBookID: "01950000-0000-7000-8000-000000000201",
                    kindRaw: NoteKindValue.voice.rawValue,
                    content: "Giving without boundaries can lead to burnout.",
                    audioDurationSec: 22,
                    audioBlobID: "01950000-0000-7000-8000-000000000203",
                    transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 13,
                    recordVersion: 3
                )
            )
            try v2Context.save()
        }

        let migratedContainer = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let migratedContext = ModelContext(migratedContainer)

        let notes = try migratedContext.fetch(FetchDescriptor<LocalNote>())
        #expect(notes.count == 1)
        let migratedNote = try #require(notes.first)
        #expect(migratedNote.id == "01950000-0000-7000-8000-000000000202")
        #expect(migratedNote.content == "Giving without boundaries can lead to burnout.")
        #expect(migratedNote.aiSummary == nil)
        #expect(migratedNote.contentUpdatedAt == nil)
        #expect(migratedNote.effectiveContentUpdatedAt == fixedDate)
        #expect(migratedNote.audioBlobID == "01950000-0000-7000-8000-000000000203")
        #expect(migratedNote.recordVersion == 3)
        #expect(migratedNote.syncSeq == 13)
    }

    @Test
    func migratesPersistedV3StoreToV4WithLocalQuoteTable() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v3-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_795_000_000)

        do {
            let v3Schema = Schema(versionedSchema: ReflectionReadSchemaV3.self)
            let v3Config = ModelConfiguration(schema: v3Schema, url: storeURL, cloudKitDatabase: .none)
            let v3Container = try ModelContainer(for: v3Schema, configurations: [v3Config])
            let v3Context = ModelContext(v3Container)

            v3Context.insert(
                LocalBook(
                    id: "01950000-0000-7000-8000-000000000301",
                    title: "Deep Work",
                    author: "Cal Newport",
                    status: .reading,
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 20,
                    recordVersion: 2
                )
            )
            v3Context.insert(
                LocalNote(
                    id: "01950000-0000-7000-8000-000000000302",
                    userBookID: "01950000-0000-7000-8000-000000000301",
                    kind: .text,
                    content: "Clarity about what matters provides clarity about what does not.",
                    aiSummary: "Focus clarifies priorities.",
                    transcriptionStatus: .ready,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    contentUpdatedAt: fixedDate,
                    syncSeq: 21,
                    recordVersion: 3
                )
            )
            try v3Context.save()
        }

        let v4Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v4Context = ModelContext(v4Container)

        let notes = try v4Context.fetch(FetchDescriptor<LocalNote>())
        #expect(notes.count == 1)
        #expect(notes.first?.aiSummary == "Focus clarifies priorities.")

        v4Context.insert(
            LocalQuote(
                id: "01950000-0000-7000-8000-000000000303",
                userBookID: "01950000-0000-7000-8000-000000000301",
                text: "What we choose to focus on and what we choose to ignore defines the quality of our life.",
                location: "p. 14",
                note: "Key anchor line",
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        try v4Context.save()

        let quotes = try v4Context.fetch(FetchDescriptor<LocalQuote>())
        #expect(quotes.count == 1)
        #expect(quotes.first?.location == "p. 14")
        #expect(quotes.first?.note == "Key anchor line")
    }

    @Test
    func `Migrates V4 store to V6 with ask note message and thread tables`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v4-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_798_000_000)

        do {
            let v4Schema = Schema(versionedSchema: ReflectionReadSchemaV4.self)
            let v4Config = ModelConfiguration(schema: v4Schema, url: storeURL, cloudKitDatabase: .none)
            let v4Container = try ModelContainer(for: v4Schema, configurations: [v4Config])
            let v4Context = ModelContext(v4Container)

            v4Context.insert(
                LocalBook(
                    id: "01950000-0000-7000-8000-000000000401",
                    title: "Give and Take",
                    author: "Adam Grant",
                    status: .reading,
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 30,
                    recordVersion: 2
                )
            )
            v4Context.insert(
                LocalNote(
                    id: "01950000-0000-7000-8000-000000000402",
                    userBookID: "01950000-0000-7000-8000-000000000401",
                    kind: .text,
                    content: "Giving without boundaries leads to burnout.",
                    transcriptionStatus: .ready,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 31,
                    recordVersion: 3
                )
            )
            v4Context.insert(
                LocalQuote(
                    id: "01950000-0000-7000-8000-000000000403",
                    userBookID: "01950000-0000-7000-8000-000000000401",
                    text: "Generosity creates value.",
                    location: "p. 112",
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 32,
                    recordVersion: 1
                )
            )
            try v4Context.save()
        }

        let v6Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v6Context = ModelContext(v6Container)

        #expect(try v6Context.fetchCount(FetchDescriptor<LocalBook>()) == 1)
        #expect(try v6Context.fetchCount(FetchDescriptor<LocalNote>()) == 1)
        #expect(try v6Context.fetchCount(FetchDescriptor<LocalQuote>()) == 1)

        v6Context.insert(
            LocalAskNoteMessage(
                id: "01950000-0000-7000-8000-000000000404",
                userBookID: "01950000-0000-7000-8000-000000000401",
                role: .assistant,
                text: "You noted the risk of burnout when giving without boundaries.",
                directQuotes: [
                    AskBookNotesQuote(
                        noteID: "01950000-0000-7000-8000-000000000402",
                        quote: "Giving without boundaries leads to burnout."
                    )
                ],
                relatedNoteIDs: ["01950000-0000-7000-8000-000000000402"],
                insufficientNotes: false,
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        try v6Context.save()

        let messages = try v6Context.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(messages.count == 1)
        let message = try #require(messages.first)
        #expect(message.role == .assistant)
        let expectedQuotes = [
            AskBookNotesQuote(
                noteID: "01950000-0000-7000-8000-000000000402",
                quote: "Giving without boundaries leads to burnout."
            )
        ]
        #expect(message.directQuotes == expectedQuotes)
        #expect(message.relatedNoteIDs == ["01950000-0000-7000-8000-000000000402"])
    }

    @Test
    func `Migrates V5 store to V6 preserving legacy unthreaded messages and adding thread table`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v5-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_799_000_000)
        let bookID = "01950000-0000-7000-8000-000000000501"
        let legacyMessageID = "01950000-0000-7000-8000-000000000502"

        do {
            let v5Schema = Schema(versionedSchema: ReflectionReadSchemaV5.self)
            let v5Config = ModelConfiguration(schema: v5Schema, url: storeURL, cloudKitDatabase: .none)
            let v5Container = try ModelContainer(for: v5Schema, configurations: [v5Config])
            let v5Context = ModelContext(v5Container)

            v5Context.insert(
                LocalBook(
                    id: bookID,
                    title: "Give and Take",
                    author: "Adam Grant",
                    status: .reading,
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 40,
                    recordVersion: 2
                )
            )
            v5Context.insert(
                ReflectionReadSchemaV5.LocalAskNoteMessage(
                    id: legacyMessageID,
                    userBookID: bookID,
                    role: .user,
                    text: "What did I say about boundaries?",
                    createdAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 41,
                    recordVersion: 1
                )
            )
            try v5Context.save()
        }

        let v6Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v6Context = ModelContext(v6Container)

        let migratedMessages = try v6Context.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(migratedMessages.count == 1)
        let legacyMessage = try #require(migratedMessages.first)
        #expect(legacyMessage.id == legacyMessageID)
        #expect(legacyMessage.threadID == nil)
        #expect(legacyMessage.text == "What did I say about boundaries?")
        #expect(legacyMessage.syncSeq == 41)
        #expect(legacyMessage.recordVersion == 1)

        let threadID = "01950000-0000-7000-8000-000000000503"
        v6Context.insert(
            LocalAskNoteThread(
                id: threadID,
                userBookID: bookID,
                title: "Work examples",
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        v6Context.insert(
            LocalAskNoteMessage(
                id: "01950000-0000-7000-8000-000000000504",
                userBookID: bookID,
                threadID: threadID,
                role: .user,
                text: "How can I apply this at work?",
                createdAt: fixedDate.addingTimeInterval(60),
                updatedAt: fixedDate.addingTimeInterval(60)
            )
        )
        try v6Context.save()

        let threads = try v6Context.fetch(FetchDescriptor<LocalAskNoteThread>())
        #expect(threads.count == 1)
        #expect(threads.first?.title == "Work examples")
        let allMessages = try v6Context.fetch(FetchDescriptor<LocalAskNoteMessage>())
        #expect(allMessages.count == 2)
        #expect(allMessages.first(where: { $0.threadID == threadID })?.text == "How can I apply this at work?")
    }

    @Test
    func `Migrates V6 store to V7 with theme defaults, action confirmation fallback, and reflect answer table`() throws
    {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "swiftdata-v6-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appending(path: "reflection_read.store", directoryHint: .notDirectory)
        let fixedDate = Date(timeIntervalSince1970: 1_801_000_000)
        let bookID = "01950000-0000-7000-8000-000000000601"
        let reflectionID = "01950000-0000-7000-8000-000000000602"
        let uneditedActionID = "01950000-0000-7000-8000-000000000603"
        let editedActionID = "01950000-0000-7000-8000-000000000604"
        let completedActionID = "01950000-0000-7000-8000-000000000605"

        do {
            let v6Schema = Schema(versionedSchema: ReflectionReadSchemaV6.self)
            let v6Config = ModelConfiguration(schema: v6Schema, url: storeURL, cloudKitDatabase: .none)
            let v6Container = try ModelContainer(for: v6Schema, configurations: [v6Config])
            let v6Context = ModelContext(v6Container)

            v6Context.insert(
                LocalBook(
                    id: bookID,
                    title: "The Culture Code",
                    author: "Daniel Coyle",
                    status: .reading,
                    notesCount: 1,
                    createdAt: fixedDate,
                    updatedAt: fixedDate
                )
            )
            v6Context.insert(
                ReflectionReadSchemaV6.LocalReflection(
                    id: reflectionID,
                    userBookID: bookID,
                    version: 1,
                    status: .ready,
                    whatStayed: "Safety signals build trust.",
                    summaryShort: "Short summary.",
                    generatedAt: fixedDate,
                    updatedAt: fixedDate,
                    syncSeq: 50,
                    recordVersion: 2
                )
            )
            v6Context.insert(
                ReflectionReadSchemaV6.LocalReflectionAction(
                    id: uneditedActionID,
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: "Legacy AI suggestion",
                    isCompleted: false,
                    isUserEdited: false,
                    sortOrder: 0,
                    updatedAt: fixedDate
                )
            )
            v6Context.insert(
                ReflectionReadSchemaV6.LocalReflectionAction(
                    id: editedActionID,
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: "User edited action",
                    isCompleted: false,
                    isUserEdited: true,
                    sortOrder: 1,
                    updatedAt: fixedDate
                )
            )
            v6Context.insert(
                ReflectionReadSchemaV6.LocalReflectionAction(
                    id: completedActionID,
                    userBookID: bookID,
                    reflectionID: reflectionID,
                    text: "Completed legacy action",
                    isCompleted: true,
                    completedAt: fixedDate,
                    isUserEdited: false,
                    sortOrder: 2,
                    updatedAt: fixedDate
                )
            )
            try v6Context.save()
        }

        let v7Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v7Context = ModelContext(v7Container)

        let reflections = try v7Context.fetch(FetchDescriptor<LocalReflection>())
        let migratedReflection = try #require(reflections.first(where: { $0.id == reflectionID }))
        #expect(migratedReflection.version == 1)
        #expect(migratedReflection.status == .ready)
        #expect(migratedReflection.whatStayed == "Safety signals build trust.")
        #expect(migratedReflection.summaryShort == "Short summary.")
        #expect(migratedReflection.generatedAt == fixedDate)
        #expect(migratedReflection.stale == false)
        #expect(migratedReflection.updatedAt == fixedDate)
        #expect(migratedReflection.usesStructuredThemes == false)
        #expect(migratedReflection.themesData.isEmpty)
        #expect(migratedReflection.themes.isEmpty)
        #expect(migratedReflection.personalConnectionsAnswerID == nil)
        #expect(migratedReflection.sourceNoteFingerprintsData.isEmpty)
        #expect(migratedReflection.sourceNoteFingerprints.isEmpty)
        #expect(migratedReflection.syncSeq == 50)
        #expect(migratedReflection.recordVersion == 2)

        let actions = try v7Context.fetch(FetchDescriptor<LocalReflectionAction>())
        let unedited = try #require(actions.first(where: { $0.id == uneditedActionID }))
        let edited = try #require(actions.first(where: { $0.id == editedActionID }))
        let completed = try #require(actions.first(where: { $0.id == completedActionID }))
        #expect(unedited.confirmationStateRaw == nil)
        #expect(unedited.confirmationState == .needsReview)
        #expect(edited.confirmationStateRaw == nil)
        #expect(edited.confirmationState == .confirmed)
        #expect(completed.confirmationStateRaw == nil)
        #expect(completed.confirmationState == .confirmed)

        let answerID = "01950000-0000-7000-8000-000000000606"
        v7Context.insert(
            LocalReflectAnswer(
                id: answerID,
                userBookID: bookID,
                question: "How do you spot hesitation?",
                answer: "People stay quiet after the first strong opinion.",
                relatedNoteIDs: ["note-1"],
                answeredAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        try v7Context.save()

        let answers = try v7Context.fetch(FetchDescriptor<LocalReflectAnswer>())
        try #require(answers.count == 1)
        let savedAnswer = try #require(answers.first)
        #expect(savedAnswer.id == answerID)
        #expect(savedAnswer.userBookID == bookID)
        #expect(savedAnswer.question == "How do you spot hesitation?")
        #expect(savedAnswer.answer == "People stay quiet after the first strong opinion.")
        #expect(savedAnswer.relatedNoteIDs == ["note-1"])
        #expect(savedAnswer.answeredAt == fixedDate)
        #expect(savedAnswer.updatedAt == fixedDate)
    }

    @Test(
        arguments: [
            (nil as ActionConfirmationState?, false, false, ActionConfirmationState.needsReview),
            (nil, true, false, .confirmed),
            (nil, false, true, .confirmed),
            (.confirmed, false, false, .confirmed),
            (.needsReview, true, true, .needsReview),
        ]
    )
    func `Action confirmationState honors explicit raw value before legacy fallback`(
        explicit: ActionConfirmationState?,
        isUserEdited: Bool,
        isCompleted: Bool,
        expected: ActionConfirmationState
    ) {
        let action = LocalReflectionAction(
            id: "a1",
            userBookID: "b1",
            text: "Practice",
            isCompleted: isCompleted,
            isUserEdited: isUserEdited,
            confirmationState: explicit
        )
        #expect(action.confirmationState == expected)

        let invalid = LocalReflectionAction(
            id: "a2",
            userBookID: "b1",
            text: "Practice",
            isCompleted: isCompleted,
            isUserEdited: isUserEdited
        )
        invalid.confirmationStateRaw = "unknown_state"
        #expect(invalid.confirmationState == ((isUserEdited || isCompleted) ? .confirmed : .needsReview))
    }
}
