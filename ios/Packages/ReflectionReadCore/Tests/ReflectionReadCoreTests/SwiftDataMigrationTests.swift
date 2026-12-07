import Foundation
import SwiftData
import Testing
@testable import ReflectionReadCore

struct SwiftDataMigrationTests {
    @Test
    func migratesPersistedV1StoreToV2WithE2EEDefaults() throws {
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

        // Re-open the same SQLite file using the V2 container and migration plan.
        let v2Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v2Context = ModelContext(v2Container)

        let books = try v2Context.fetch(FetchDescriptor<LocalBook>())
        #expect(books.count == 1)
        let book = try #require(books.first)
        #expect(book.title == "Deep Work")
        #expect(book.syncSeq == 7)
        #expect(book.recordVersion == 0)
        #expect(book.customCoverBlobID == nil)

        let notes = try v2Context.fetch(FetchDescriptor<LocalNote>())
        #expect(notes.count == 1)
        let note = try #require(notes.first)
        #expect(note.content == "Eliminate shallow work.")
        #expect(note.aiSummary == nil)
        #expect(note.recordVersion == 0)
        #expect(note.audioBlobID == nil)

        let profiles = try v2Context.fetch(FetchDescriptor<LocalReaderProfile>())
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

        let syncStates = try v2Context.fetch(FetchDescriptor<LocalSyncState>())
        #expect(syncStates.first?.cursor == 42)
    }

    @Test
    func migratesPersistedV2StoreToV3WithDefaultNilAISummary() throws {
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

        let v3Container = try ModelContainerFactory.makePersistentContainer(storeURL: storeURL)
        let v3Context = ModelContext(v3Container)

        let notes = try v3Context.fetch(FetchDescriptor<LocalNote>())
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
}
