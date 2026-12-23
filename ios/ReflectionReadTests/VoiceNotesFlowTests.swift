import AVFoundation
import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
@testable import ReflectionRead

@MainActor
struct VoiceNotesFlowTests {
    private static let testUserID = "01950000-0000-7000-8000-000000000001"
    private static let testMasterKey = Data((0..<32).map(UInt8.init))

    @Test
    func textNoteCreateEditAndDeletePersistOfflineAndQueueOutbox() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "notes-flow-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            mediaClient: AppStubMediaClient(),
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: VoiceAudioFileStore(baseDirectory: tempDir)
        )

        let bookID = try await coordinator.addBook(
            AddBookMutation(id: UUIDv7.generate(), title: "Give and Take", author: "Adam Grant"),
            coverURLString: nil,
            coverUpload: nil
        )
        let noteID = UUIDv7.generate()
        _ = try await coordinator.createTextNote(
            CreateTextNoteMutation(
                id: noteID,
                userBookID: bookID,
                content: "Initial thought",
                createdAt: Date()
            )
        )
        try await coordinator.updateNote(noteID: noteID, content: "Edited thought")

        let readContext = ModelContext(container)
        let savedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(savedNote.content == "Edited thought")
        #expect(savedNote.kind == .text)
        let bookAfterCreate = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(bookAfterCreate.notesCount == 1)

        try await coordinator.deleteNote(noteID: noteID)
        let deletedNote = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(deletedNote.deletedAt != nil)
        let bookAfterDelete = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(bookAfterDelete.notesCount == 0)
    }

    @Test
    func secondaryDeviceDownloadDecryptsEncryptedBlobCachesAudioLocallyAndUpdatesSwiftData() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "notes-download-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let bookID = "01950000-0000-7000-8000-000000000811"
        let noteID = "01950000-0000-7000-8000-000000000812"
        let blobID = "01950000-0000-7000-8000-000000000813"
        let expectedPlaintextAudio = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let encryptedBlob = try VaultCrypto.encryptBlob(
            expectedPlaintextAudio,
            masterKey: Self.testMasterKey,
            userID: Self.testUserID,
            blobID: blobID
        )

        let seedContext = ModelContext(container)
        seedContext.insert(LocalBook(id: bookID, title: "Give and Take", author: "Adam Grant", syncSeq: 10))
        seedContext.insert(
            LocalNote(
                id: noteID,
                userBookID: bookID,
                kind: .voice,
                content: "Synced from another device",
                waveformPeaks: Array(repeating: 0.5, count: 40),
                audioDurationSec: 20,
                audioSizeBytes: expectedPlaintextAudio.count,
                localAudioPath: nil,
                audioBlobID: blobID,
                transcriptionStatus: .ready,
                syncSeq: 20
            )
        )
        try seedContext.save()

        let audioStore = VoiceAudioFileStore(baseDirectory: tempDir)
        let downloadedURLs = Mutex<[URL]>([])
        let mediaClient = AppStubMediaClient(downloadHandler: { remoteURL, destinationURL throws(APIError) in
            downloadedURLs.withLock { $0.append(remoteURL) }
            do {
                try FileManager.default.createDirectory(
                    at: destinationURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try encryptedBlob.write(to: destinationURL)
            } catch {
                throw .unavailable("download failed")
            }
        })
        let apiClient = AppStubAPIClient(
            blobDownloadURLHandler: { requestedBlobID in
                #expect(requestedBlobID == blobID)
                return SignedBlobDownloadURL(
                    downloadURL: URL(
                        string:
                            "https://storage.googleapis.com/reflection-read-user-media/users/u1/blobs/\(requestedBlobID).enc?sig=ok"
                    )!,
                    expiresAt: Date().addingTimeInterval(900)
                )
            }
        )
        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: audioStore,
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        let cachedURL = try await coordinator.downloadVoiceNoteAudio(noteID: noteID)
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))
        #expect(try Data(contentsOf: cachedURL) == expectedPlaintextAudio)
        #expect(downloadedURLs.withLock { $0.count } == 1)

        let readContext = ModelContext(container)
        let note = try #require(try readContext.fetch(FetchDescriptor<LocalNote>()).first)
        #expect(note.localAudioPath == cachedURL.path)

        await coordinator.wipeLocalData()
        #expect(FileManager.default.fileExists(atPath: cachedURL.path) == false)
    }

    @Test
    func audioPlayerDeduplicatesInFlightDownloadAndCancelsOnSecondTap() async throws {
        let gate = TestAsyncGate()
        let downloadCount = Mutex<Int>(0)
        let tempFile = FileManager.default.temporaryDirectory.appending(
            path: "unused-download-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let player = VoiceAudioPlayerController { _ throws(APIError) in
            downloadCount.withLock { $0 += 1 }
            await gate.signalStartedAndWaitToResume()
            return tempFile
        }

        let firstPlay = Task {
            await player.togglePlayback(noteID: "n1", localAudioPath: nil)
        }
        await gate.waitUntilStarted()
        #expect(player.loadingNoteID == "n1")

        // Second tap while downloading cancels the pending download instead of starting a duplicate one.
        await player.togglePlayback(noteID: "n1", localAudioPath: nil)
        await gate.resume()
        await firstPlay.value

        #expect(downloadCount.withLock { $0 } == 1)
        #expect(player.loadingNoteID == nil)
        #expect(player.playingNoteID == nil)
    }

    @Test
    func audioPlayerCancelsLocalPlaybackPreparationOnSecondTap() async throws {
        let gate = TestAsyncGate()
        let localCheckCount = Mutex<Int>(0)
        let downloadCount = Mutex<Int>(0)
        let tempWAV = FileManager.default.temporaryDirectory.appending(path: "local-cancel-\(UUID().uuidString).wav")
        try Self.writeSilentWAVFile(to: tempWAV, durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        let player = VoiceAudioPlayerController(
            downloadAudio: { _ throws(APIError) in
                downloadCount.withLock { $0 += 1 }
                throw .unavailable("should not download local file")
            },
            fileExists: { _ in
                localCheckCount.withLock { $0 += 1 }
                await gate.signalStartedAndWaitToResume()
                return true
            }
        )

        let firstPlay = Task {
            await player.togglePlayback(noteID: "local-cancel-1", localAudioPath: tempWAV.path)
        }
        await gate.waitUntilStarted()
        #expect(player.loadingNoteID == "local-cancel-1")

        // Second tap while local file preparation is suspended cancels playback cleanly.
        await player.togglePlayback(noteID: "local-cancel-1", localAudioPath: tempWAV.path)
        await gate.resume()
        await firstPlay.value

        #expect(localCheckCount.withLock { $0 } == 1)
        #expect(downloadCount.withLock { $0 } == 0)
        #expect(player.loadingNoteID == nil)
        #expect(player.playingNoteID == nil)
        #expect(player.isPlaying == false)
        #expect(player.errorPresentation == nil)
    }

    @Test
    func missingRecordingWaitsForLibraryTransfersBeforeDownloading() async {
        let requests = Mutex(0)
        let player = VoiceAudioPlayerController { _ throws(APIError) in
            requests.withLock { $0 += 1 }
            throw .unavailable("No recording")
        }

        await player.togglePlayback(noteID: "missing", localAudioPath: "/missing.m4a", allowDownload: false)
        #expect(requests.withLock { $0 } == 0)
        #expect(player.loadingNoteID == nil)
        #expect(player.playingNoteID == nil)
        #expect(player.errorPresentation != nil)

        await player.togglePlayback(noteID: "missing", localAudioPath: nil, allowDownload: true)
        #expect(requests.withLock { $0 } == 1)
    }

    @Test
    func audioPlayerPlaysPausesSeeksAndStopsLocalRecording() async throws {
        let tempWAV = FileManager.default.temporaryDirectory.appending(path: "local-tone-\(UUID().uuidString).wav")
        try Self.writeSilentWAVFile(to: tempWAV, durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        let player = VoiceAudioPlayerController { _ throws(APIError) in
            throw .unavailable("should play locally without downloading")
        }

        await player.togglePlayback(noteID: "local-1", localAudioPath: tempWAV.path, allowDownload: false)
        #expect(player.playingNoteID == "local-1")
        #expect(player.isPlaying == true)
        #expect(player.duration >= 1.5)

        player.seek(noteID: "local-1", fraction: 0.5)
        #expect(player.progress >= 0.45 && player.progress <= 0.55)

        await player.togglePlayback(noteID: "local-1", localAudioPath: tempWAV.path)
        #expect(player.isPlaying == false)
        #expect(player.playingNoteID == "local-1")

        player.stop()
        #expect(player.playingNoteID == nil)
        #expect(player.progress == 0)
    }

    @Test
    func downloadVoiceNoteAudioFailsCleanlyWhenNoteIsAlreadyDeleted() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "deleted-download-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try ModelContainerFactory.makeInMemoryContainer()
        let noteID = "01950000-0000-7000-8000-000000000899"
        let audioStore = VoiceAudioFileStore(baseDirectory: tempDir)
        let expectedPath = try audioStore.audioFileURL(noteID: noteID).path

        let keyStore = AppTestVaultKeyStore(userID: Self.testUserID, masterKey: Self.testMasterKey)
        let coordinator = AppSyncCoordinator(
            modelContainer: container,
            apiClient: AppStubAPIClient(),
            mediaClient: AppStubMediaClient(),
            vaultKeyStore: keyStore,
            initialUserID: Self.testUserID,
            coverFileStore: BookCoverFileStore(baseDirectory: tempDir),
            voiceAudioFileStore: audioStore,
            dictationDirectory: tempDir.appending(path: "Dictation", directoryHint: .isDirectory)
        )

        await #expect(throws: APIError.self) {
            _ = try await coordinator.downloadVoiceNoteAudio(noteID: noteID)
        }
        #expect(FileManager.default.fileExists(atPath: expectedPath) == false)
    }

    @Test
    func audioPlayerMapsDownloadAPIErrorsWithPaywallAndRetryFlags() async {
        let proPlayer = VoiceAudioPlayerController { _ throws(APIError) in
            throw .proRequired("Pro unlocks voice playback.")
        }
        await proPlayer.togglePlayback(noteID: "pro-note", localAudioPath: nil)
        #expect(proPlayer.errorPresentation?.opensPaywall == true)
        #expect(proPlayer.errorPresentation?.isRetryable == false)

        let offlinePlayer = VoiceAudioPlayerController { _ throws(APIError) in
            throw .unavailable("Network unavailable")
        }
        await offlinePlayer.togglePlayback(noteID: "offline-note", localAudioPath: nil)
        #expect(offlinePlayer.errorPresentation?.opensPaywall == false)
        #expect(offlinePlayer.errorPresentation?.isRetryable == true)
    }

    @Test
    func audioPlayerSwitchesTracksAndClampsSeekBounds() async throws {
        let track1 = FileManager.default.temporaryDirectory.appending(path: "track-1-\(UUID().uuidString).wav")
        let track2 = FileManager.default.temporaryDirectory.appending(path: "track-2-\(UUID().uuidString).wav")
        try Self.writeSilentWAVFile(to: track1, durationSeconds: 2.0)
        try Self.writeSilentWAVFile(to: track2, durationSeconds: 2.0)
        defer {
            try? FileManager.default.removeItem(at: track1)
            try? FileManager.default.removeItem(at: track2)
        }

        let player = VoiceAudioPlayerController { _ throws(APIError) in
            throw .unavailable("should play local track")
        }

        await player.togglePlayback(noteID: "track-1", localAudioPath: track1.path)
        #expect(player.playingNoteID == "track-1")
        #expect(player.isPlaying == true)

        await player.togglePlayback(noteID: "track-2", localAudioPath: track2.path)
        #expect(player.playingNoteID == "track-2")
        #expect(player.isPlaying == true)

        player.seek(noteID: "track-2", fraction: -0.5)
        #expect(player.progress == 0)
        #expect(player.currentTime == 0)

        player.seek(noteID: "track-2", fraction: 1.5)
        #expect(player.progress == 1)
        #expect(player.currentTime == player.duration)

        player.stop()
        #expect(player.playingNoteID == nil)
    }

    @Test
    func voiceAudioFileStoreWipesStoredFilesWithoutRecreatingMissingDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "audio-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VoiceAudioFileStore(baseDirectory: tempDir)
        let audioDir = tempDir.appending(path: "Audio", directoryHint: .isDirectory)

        store.wipeAllStoredAudio()
        #expect(FileManager.default.fileExists(atPath: audioDir.path) == false)

        let fileURL = try store.audioFileURL(noteID: "note-1")
        try Data([0x01, 0x02]).write(to: fileURL)
        try store.applyProtection(to: fileURL)
        #expect(FileManager.default.fileExists(atPath: fileURL.path) == true)

        store.wipeAllStoredAudio()
        #expect(FileManager.default.fileExists(atPath: audioDir.path) == false)
    }

    private static func writeSilentWAVFile(to url: URL, durationSeconds: Double) throws {
        let sampleRate: UInt32 = 8000
        let numSamples = UInt32(Double(sampleRate) * durationSeconds)
        let dataSize = numSamples * 2
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(withUnsafeBytes(of: (36 + dataSize).littleEndian) { Data($0) })
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: (sampleRate * 2).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(2).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(16).littleEndian) { Data($0) })
        data.append(contentsOf: "data".utf8)
        data.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        data.append(Data(count: Int(dataSize)))
        try data.write(to: url)
    }
}
