import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing

@Suite("Encrypted Voice Note Blob Upload and Cleanup")
struct SyncEngineVoiceUploadTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private static let userID = "01950000-0000-7000-8000-000000000099"
    private static let masterKey = Data((0..<32).map(UInt8.init))
    private static let credentials = VaultSyncCredentials(userID: userID, masterKey: masterKey)

    private func makeTempAudioFile(contents: Data = Data("fake-aac-audio-payload".utf8)) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "sync-voice-\(UUID().uuidString).m4a")
        try contents.write(to: url)
        return url
    }

    @Test("Voice note upload encrypts audio with RRE1 streaming blob format and pushes encrypted note record")
    func voiceNoteEncryptsBlobAndPushesNoteRecord() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let plaintextAudio = Data("m4a-voice-memo-bytes-for-e2ee-verification".utf8)
        let audioURL = try makeTempAudioFile(contents: plaintextAudio)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let uploadedCiphertext = Mutex<Data?>(nil)
        let uploadedHeaders = Mutex<[String: String]>([:])
        let mediaClient = FakeMediaTransferClient(uploadHandler: { localURL, upload in
            let data = (try? Data(contentsOf: localURL)) ?? Data()
            uploadedCiphertext.withLock { $0 = data }
            uploadedHeaders.withLock { $0 = upload.uploadHeaders }
        })
        let apiClient = FakeAPIClient()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let noteID = "01950000-0000-7000-8000-000000000901"
        let bookID = "01950000-0000-7000-8000-000000000900"
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: noteID,
                userBookID: bookID,
                localAudioPath: audioURL.path,
                audioDurationSec: 12,
                audioSizeBytes: plaintextAudio.count,
                waveformPeaks: [0.2, 0.8],
                createdAt: Self.fixedNow,
                localTranscript: "On-device transcript text"
            )
        )

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 2)
        #expect(report.pendingOutboxCount == 0)

        let readContext = ModelContext(container)
        let storedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        let blobID = try #require(storedNote.audioBlobID)
        #expect(storedNote.content == "On-device transcript text")
        #expect(storedNote.transcriptionStatus == .ready)
        #expect(storedNote.recordVersion == 1)

        let ciphertext = try #require(uploadedCiphertext.withLock { $0 })
        #expect(ciphertext.starts(with: VaultCrypto.blobMagic))
        #expect(uploadedHeaders.withLock { $0 }["Content-Type"] == "application/octet-stream")

        let decryptedAudio = try VaultCrypto.decryptBlob(
            ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            blobID: blobID
        )
        #expect(decryptedAudio == plaintextAudio)

        let pushedItem = try #require(await apiClient.pushedBatches.first?.first)
        #expect(pushedItem.recordID == noteID)
        let decryptedEnvelope = try EncryptedRecordEnvelope.decrypt(
            pushedItem.ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: noteID,
            version: 1
        )
        if case let .note(payload) = decryptedEnvelope.payload {
            #expect(payload.audioBlobID == blobID)
            #expect(payload.content == "On-device transcript text")
        } else {
            Issue.record("Expected decrypted note payload")
        }
    }

    @Test("HTTP 403 expired signed blob upload URL refreshes InitBlobUpload and succeeds on retry")
    func expiredSignedBlobUploadRefreshesAndRetries() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let attempts = Mutex<Int>(0)
        let mediaClient = FakeMediaTransferClient(uploadHandler: { _, _ throws(APIError) in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                throw .mediaTransferFailed(403)
            }
        })
        let apiClient = FakeAPIClient()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: "01950000-0000-7000-8000-000000000902",
                userBookID: "01950000-0000-7000-8000-000000000900",
                localAudioPath: audioURL.path,
                audioDurationSec: 8,
                audioSizeBytes: 22,
                waveformPeaks: [0.3],
                createdAt: Self.fixedNow,
                localTranscript: "Retry voice note"
            )
        )

        let first = try await engine.syncNow(ignoreBackoff: true)
        #expect(first.pendingOutboxCount == 2)
        #expect(await apiClient.pushedBatches.isEmpty)

        let second = try await engine.syncNow(ignoreBackoff: true)
        #expect(second.pendingOutboxCount == 0)
        #expect(await apiClient.pushedBatches.count == 1)
        let initCalls = await apiClient.calls.filter { $0.procedure == "InitBlobUpload" }
        #expect(initCalls.count == 2)
    }

    @Test("Deleting an unsynced voice note prunes its unstarted blob upload without calling DeleteBlob")
    func deletingUnsyncedVoiceNoteSkipsDeleteBlobRPC() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let apiClient = FakeAPIClient()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let noteID = "01950000-0000-7000-8000-000000000903"
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: noteID,
                userBookID: "01950000-0000-7000-8000-000000000900",
                localAudioPath: audioURL.path,
                audioDurationSec: 5,
                audioSizeBytes: 22,
                waveformPeaks: [0.4],
                createdAt: Self.fixedNow,
                localTranscript: "Temporary memo"
            )
        )
        #expect(try await engine.pendingOutboxCount() == 2)

        try await engine.deleteNoteLocally(noteID: noteID)
        #expect(try await engine.pendingOutboxCount() == 0)
        #expect(FileManager.default.fileExists(atPath: audioURL.path) == false)

        let report = try await engine.syncNow(ignoreBackoff: true)
        #expect(report.flushedCount == 0)
        #expect(await apiClient.deletedBlobIDs.isEmpty)
        #expect(await apiClient.pushedBatches.isEmpty)
    }

    @Test("Failed encrypted blob upload blocks its target metadata record until blob upload succeeds")
    func failedBlobUploadBlocksTargetNoteRecordPush() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let shouldFailUpload = Mutex<Bool>(true)
        let mediaClient = FakeMediaTransferClient(uploadHandler: { _, _ throws(APIError) in
            if shouldFailUpload.withLock({ $0 }) {
                throw .unavailable("Simulated GCS outage")
            }
        })
        let apiClient = FakeAPIClient()

        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let noteID = "01950000-0000-7000-8000-000000000904"
        try await engine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: noteID,
                userBookID: "01950000-0000-7000-8000-000000000900",
                localAudioPath: audioURL.path,
                audioDurationSec: 8,
                audioSizeBytes: 22,
                waveformPeaks: [0.3],
                createdAt: Self.fixedNow,
                localTranscript: "Blocked until blob lands"
            )
        )

        let firstReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(firstReport.flushedCount == 0)
        #expect(firstReport.pendingOutboxCount == 2)
        #expect(await apiClient.pushedBatches.isEmpty)

        shouldFailUpload.withLock { $0 = false }
        let secondReport = try await engine.syncNow(ignoreBackoff: true)
        #expect(secondReport.flushedCount == 2)
        #expect(secondReport.pendingOutboxCount == 0)
        #expect(await apiClient.pushedBatches.count == 1)
    }

    @Test("Updating a soft-deleted note throws notFound without re-enqueueing an outbox entry")
    func updateNoteLocallyRejectsSoftDeletedNote() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let engine = await SyncEngine.create(
            modelContainer: container,
            apiClient: FakeAPIClient(),
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { Self.credentials },
            now: { Self.fixedNow }
        )

        let noteID = "01950000-0000-7000-8000-000000000905"
        try await engine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: noteID,
                userBookID: "01950000-0000-7000-8000-000000000900",
                content: "Initial text",
                createdAt: Self.fixedNow
            )
        )
        try await engine.deleteNoteLocally(noteID: noteID)
        #expect(try await engine.pendingOutboxCount() == 0)

        await #expect(throws: APIError.self) {
            try await engine.updateNoteLocally(noteID: noteID, content: "Late transcript")
        }
        #expect(try await engine.pendingOutboxCount() == 0)
    }
}
