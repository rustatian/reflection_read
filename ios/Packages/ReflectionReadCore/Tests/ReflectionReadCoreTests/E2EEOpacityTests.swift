import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing

@Suite("Zero-Knowledge E2EE Wire Opacity and Fresh-Install Recovery Restore")
struct E2EEOpacityTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private static let userID = "01950000-0000-7000-8000-000000000991"

    @Test("Synced records and blobs hide all plaintext and media headers and restore identically via Recovery Key")
    func wirePayloadsContainZeroPlaintextAndRestoreOnFreshDevice() async throws {
        let sentinelTitle = "SecretBookTitle_9f2a"
        let sentinelAuthor = "SecretAuthor_7c4b"
        let sentinelPolishNote = "Tajna notatka po polsku 8b1d"
        let sentinelVoiceTranscript = "ConfidentialTranscript_4e9f"
        let sentinelProfileName = "ValeryPrivateName_3a6c"
        let sentinelReflection = "PrivateAhaMoment_6d0e"
        let sentinelAction = "PrivateActionStep_1c7d"
        let sentinelInsight = "PrivateReadingInsight_2b5e"
        let sentinelQuote = "ConfidentialQuoteText_9d3a"
        let sentinelQuoteNote = "ConfidentialQuoteNote_4c1f"
        let sentinelAskThreadTitle = "ConfidentialAskThread_7b2c"
        let sentinelAskQuestion = "ConfidentialAskQuestion_8a2d"
        let sentinelAskAnswer = "ConfidentialAskAnswer_6f1c"
        let sentinelAskQuote = "ConfidentialAskQuote_3e9b"
        let sentinelThemeTitle = "ConfidentialThemeTitle_2a4f"
        let sentinelThemeHeadline = "ConfidentialThemeHeadline_8d1c"
        let sentinelThemeExplanation = "ConfidentialThemeExplanation_5e7b"
        let sentinelReflectQuestion = "ConfidentialReflectQuestion_9c3d"
        let sentinelReflectAnswer = "ConfidentialReflectAnswer_4f8a"
        let sentinelAudioBody = "SecretVoiceBytes_5a8e"

        // Realistic ISO BMFF .m4a and JPEG JFIF magic headers + sentinel bodies.
        var rawM4AData = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20])
        rawM4AData.append(Data(sentinelAudioBody.utf8))
        var rawJPEGData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00])
        rawJPEGData.append(Data(sentinelProfileName.utf8))

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "e2ee-opacity-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let voiceURL = tempDir.appending(path: "voice.m4a")
        let coverURL = tempDir.appending(path: "cover.jpg")
        let avatarURL = tempDir.appending(path: "avatar.jpg")
        try rawM4AData.write(to: voiceURL)
        try rawJPEGData.write(to: coverURL)
        try rawJPEGData.write(to: avatarURL)

        let masterKey = VaultCrypto.generateMasterKey()
        let recoveryKey = RecoveryKey.generate()
        let wrappedVault = try VaultCrypto.wrapMasterKey(masterKey, with: recoveryKey, userID: Self.userID)

        // Vault wrapping metadata must never expose plaintext master key or recovery key bytes.
        #expect(wrappedVault.wrappedMasterKey.range(of: masterKey) == nil)
        #expect(wrappedVault.wrappedMasterKey.range(of: recoveryKey.rawData) == nil)
        #expect(wrappedVault.recoverySalt.range(of: masterKey) == nil)

        let uploadedBlobs = Mutex<[String: (data: Data, contentType: String)]>([:])
        let mediaClient = FakeMediaTransferClient(uploadHandler: { localURL, uploadInfo throws(APIError) in
            let data: Data
            do {
                data = try Data(contentsOf: localURL)
            } catch {
                throw .localStorageFailed("Could not read encrypted blob file.")
            }
            let contentType = uploadInfo.uploadHeaders["Content-Type"] ?? ""
            uploadedBlobs.withLock { $0[uploadInfo.objectKey] = (data, contentType) }
        })
        let apiClient = FakeAPIClient()

        let deviceAContainer = try ModelContainerFactory.makeInMemoryContainer()
        let deviceAEngine = await SyncEngine.create(
            modelContainer: deviceAContainer,
            apiClient: apiClient,
            mediaClient: mediaClient,
            vaultCredentialsProvider: { VaultSyncCredentials(userID: Self.userID, masterKey: masterKey) },
            now: { Self.fixedNow }
        )

        let bookID = "01950000-0000-7000-8000-000000000901"
        let textNoteID = "01950000-0000-7000-8000-000000000902"
        let voiceNoteID = "01950000-0000-7000-8000-000000000903"
        let quoteID = "01950000-0000-7000-8000-000000000904"
        let askThreadID = "01950000-0000-7000-8000-000000000907"
        let askQuestionID = "01950000-0000-7000-8000-000000000905"
        let askAnswerID = "01950000-0000-7000-8000-000000000906"

        try await deviceAEngine.updateProfileLocally(
            UpdateMeMutation(
                displayName: sentinelProfileName, roleHeadline: .set("Staff Reader"), bio: .set(sentinelPolishNote)),
            userID: Self.userID
        )
        try await deviceAEngine.enqueueAvatarUploadLocally(userID: Self.userID, localFilePath: avatarURL.path)
        try await deviceAEngine.addBookLocally(
            AddBookMutation(
                id: bookID, title: sentinelTitle, author: sentinelAuthor, pageCount: 300, currentPage: 120,
                status: .reading),
            coverUpload: BookCoverUploadMutation(userBookID: bookID, localFilePath: coverURL.path)
        )
        try await deviceAEngine.createTextNoteLocally(
            CreateTextNoteMutation(
                id: textNoteID, userBookID: bookID, content: sentinelPolishNote, createdAt: Self.fixedNow)
        )
        try await deviceAEngine.createVoiceNoteLocally(
            VoiceNoteUploadMutation(
                id: voiceNoteID,
                userBookID: bookID,
                localAudioPath: voiceURL.path,
                audioDurationSec: 12,
                audioSizeBytes: rawM4AData.count,
                waveformPeaks: [0.2, 0.7, 0.4],
                createdAt: Self.fixedNow,
                localTranscript: sentinelVoiceTranscript
            )
        )
        let reflectAnswerID = "01950000-0000-7000-8000-000000000999"
        let themeID = "01950000-0000-7000-8000-000000000998"
        try await deviceAEngine.saveReflectAnswerLocally(
            SaveReflectAnswerMutation(
                id: reflectAnswerID,
                userBookID: bookID,
                question: sentinelReflectQuestion,
                answer: sentinelReflectAnswer,
                relatedNoteIDs: [textNoteID],
                answeredAt: Self.fixedNow
            )
        )
        let actionID = "01950000-0000-7000-8000-000000000997"
        try await deviceAEngine.createBookActionLocally(
            CreateBookActionMutation(id: actionID, userBookID: bookID, text: sentinelAction, sortOrder: 0)
        )
        try await deviceAEngine.updateActionLocally(
            UpdateActionMutation(id: actionID, confirmationState: .needsReview)
        )
        try await deviceAEngine.saveGeneratedReflectionLocally(
            userBookID: bookID,
            result: StatelessReflectionResult(
                whatStayed: sentinelReflection,
                whereStuck: "Distractions",
                ahaMoments: sentinelReflection,
                personalConnections: sentinelProfileName,
                suggestedActions: [sentinelAction],
                summaryShort: sentinelReflection,
                themes: [
                    ReflectionTheme(
                        id: themeID,
                        title: sentinelThemeTitle,
                        headline: sentinelThemeHeadline,
                        explanation: sentinelThemeExplanation,
                        sourceNoteIDs: [textNoteID]
                    )
                ],
                personalConnectionsAnswerID: reflectAnswerID
            ),
            sourceNoteFingerprints: [textNoteID: ReflectionThemeDiff.noteFingerprint(for: sentinelPolishNote)],
            usesStructuredThemes: true
        )
        try await deviceAEngine.saveGeneratedInsightLocally(period: .year, keyInsight: sentinelInsight)
        try await deviceAEngine.createQuoteLocally(
            CreateQuoteMutation(
                id: quoteID,
                userBookID: bookID,
                text: sentinelQuote,
                location: "p. 88",
                note: sentinelQuoteNote,
                createdAt: Self.fixedNow
            )
        )
        try await deviceAEngine.saveAskBookNotesExchangeLocally(
            SaveAskBookNotesExchangeMutation(
                userBookID: bookID,
                threadID: askThreadID,
                initialThreadTitle: sentinelAskThreadTitle,
                questionMessageID: askQuestionID,
                question: sentinelAskQuestion,
                questionCreatedAt: Self.fixedNow,
                answerMessageID: askAnswerID,
                result: AskBookNotesResult(
                    answer: sentinelAskAnswer,
                    directQuotes: [AskBookNotesQuote(noteID: textNoteID, quote: sentinelAskQuote)],
                    relatedNoteIDs: [textNoteID],
                    insufficientNotes: false
                ),
                answerCreatedAt: Self.fixedNow.addingTimeInterval(1)
            )
        )

        let pushReport = try await deviceAEngine.syncNow(ignoreBackoff: true)
        #expect(pushReport.pendingOutboxCount == 0)
        #expect(pushReport.flushedCount >= 12)

        let forbiddenPayloads: [Data] = [
            Data(sentinelTitle.utf8),
            Data(sentinelAuthor.utf8),
            Data(sentinelPolishNote.utf8),
            Data(sentinelVoiceTranscript.utf8),
            Data(sentinelProfileName.utf8),
            Data(sentinelReflection.utf8),
            Data(sentinelAction.utf8),
            Data(sentinelInsight.utf8),
            Data(sentinelQuote.utf8),
            Data(sentinelQuoteNote.utf8),
            Data(sentinelAskThreadTitle.utf8),
            Data(sentinelAskQuestion.utf8),
            Data(sentinelAskAnswer.utf8),
            Data(sentinelAskQuote.utf8),
            Data(sentinelThemeTitle.utf8),
            Data(sentinelThemeHeadline.utf8),
            Data(sentinelThemeExplanation.utf8),
            Data(sentinelReflectQuestion.utf8),
            Data(sentinelReflectAnswer.utf8),
            Data(sentinelAudioBody.utf8),
            Data("ftypM4A".utf8),
            Data("JFIF".utf8),
            masterKey,
            recoveryKey.rawData,
        ]

        // Inspect every pushed encrypted record ciphertext on the wire.
        let pushedRecords = await apiClient.pushedBatches.flatMap { $0 }
        #expect(pushedRecords.count >= 6)
        for item in pushedRecords {
            for secret in forbiddenPayloads {
                #expect(item.ciphertext.range(of: secret) == nil)
            }
        }

        // Inspect every uploaded encrypted blob object key, Content-Type, RRE1 header, and ciphertext bytes.
        let capturedBlobs = uploadedBlobs.withLock { $0 }
        #expect(capturedBlobs.count == 3)
        for (objectKey, blob) in capturedBlobs {
            #expect(objectKey.hasSuffix(".enc"))
            #expect(objectKey.contains(".m4a") == false)
            #expect(objectKey.contains(".jpg") == false)
            #expect(blob.contentType == "application/octet-stream")
            #expect(blob.data.starts(with: VaultCrypto.blobMagic))
            for secret in forbiddenPayloads {
                #expect(blob.data.range(of: secret) == nil)
            }
        }

        // Simulate a brand-new iPhone restoring exclusively from the formatted Recovery Key + server ciphertexts.
        let parsedRecoveryKey = try RecoveryKey(parsing: recoveryKey.formatted)
        let restoredMasterKey = try VaultCrypto.unwrapMasterKey(
            wrappedVault.wrappedMasterKey,
            with: parsedRecoveryKey,
            userID: Self.userID,
            recoverySalt: wrappedVault.recoverySalt,
            vaultVersion: VaultCrypto.currentVaultVersion
        )
        try #require(restoredMasterKey == masterKey)

        let serverDTOs = pushedRecords.enumerated().map { index, item in
            EncryptedRecordDTO(
                recordID: item.recordID,
                version: item.version,
                ciphertext: item.ciphertext,
                updatedAt: Self.fixedNow,
                deletedAt: nil,
                syncSeq: Int64(index + 1)
            )
        }
        let restoreClient = FakeAPIClient(pullRecordsHandler: { cursor, _ in
            guard cursor == 0 else {
                return PullRecordsPageDTO(nextCursor: cursor, hasMore: false, serverTime: Self.fixedNow)
            }
            return PullRecordsPageDTO(
                nextCursor: Int64(serverDTOs.count),
                hasMore: false,
                serverTime: Self.fixedNow,
                records: serverDTOs
            )
        })

        let deviceBContainer = try ModelContainerFactory.makeInMemoryContainer()
        let deviceBEngine = await SyncEngine.create(
            modelContainer: deviceBContainer,
            apiClient: restoreClient,
            mediaClient: FakeMediaTransferClient(),
            vaultCredentialsProvider: { VaultSyncCredentials(userID: Self.userID, masterKey: restoredMasterKey) },
            now: { Self.fixedNow }
        )

        let restoreReport = try await deviceBEngine.syncNow(ignoreBackoff: true)
        #expect(restoreReport.pulledPages == 1)

        let readContext = ModelContext(deviceBContainer)
        let restoredBook = try #require(try readContext.fetch(FetchDescriptor<LocalBook>()).first)
        #expect(restoredBook.title == sentinelTitle)
        #expect(restoredBook.author == sentinelAuthor)

        let restoredNotes = try readContext.fetch(FetchDescriptor<LocalNote>())
        let restoredTextNote = try #require(restoredNotes.first(where: { $0.id == textNoteID }))
        #expect(restoredTextNote.content == sentinelPolishNote)

        let restoredVoiceNote = try #require(restoredNotes.first(where: { $0.id == voiceNoteID }))
        #expect(restoredVoiceNote.content == sentinelVoiceTranscript)
        let voiceBlobID = try #require(restoredVoiceNote.audioBlobID)

        let restoredReflection = try #require(try readContext.fetch(FetchDescriptor<LocalReflection>()).first)
        #expect(restoredReflection.whatStayed == sentinelReflection)
        #expect(restoredReflection.usesStructuredThemes == true)
        #expect(restoredReflection.personalConnectionsAnswerID == reflectAnswerID)
        #expect(restoredReflection.themes.count == 1)
        #expect(restoredReflection.themes.first?.id == themeID)
        #expect(restoredReflection.themes.first?.title == sentinelThemeTitle)
        #expect(restoredReflection.themes.first?.headline == sentinelThemeHeadline)
        #expect(restoredReflection.themes.first?.explanation == sentinelThemeExplanation)
        #expect(
            restoredReflection.sourceNoteFingerprints[textNoteID]
                == ReflectionThemeDiff.noteFingerprint(for: sentinelPolishNote)
        )

        let restoredActions = try readContext.fetch(FetchDescriptor<LocalReflectionAction>())
        #expect(restoredActions.count == 1)
        let restoredAction = try #require(restoredActions.first)
        #expect(restoredAction.id == actionID)
        #expect(restoredAction.text == sentinelAction)
        #expect(restoredAction.confirmationStateRaw == ActionConfirmationState.needsReview.rawValue)
        #expect(restoredAction.confirmationState == .needsReview)

        let restoredReflectAnswer = try #require(try readContext.fetch(FetchDescriptor<LocalReflectAnswer>()).first)
        #expect(restoredReflectAnswer.id == reflectAnswerID)
        #expect(restoredReflectAnswer.question == sentinelReflectQuestion)
        #expect(restoredReflectAnswer.answer == sentinelReflectAnswer)
        #expect(restoredReflectAnswer.relatedNoteIDs == [textNoteID])

        let restoredInsight = try #require(try readContext.fetch(FetchDescriptor<LocalInsightSnapshot>()).first)
        #expect(restoredInsight.keyInsight == sentinelInsight)

        let restoredQuote = try #require(try readContext.fetch(FetchDescriptor<LocalQuote>()).first)
        #expect(restoredQuote.id == quoteID)
        #expect(restoredQuote.text == sentinelQuote)
        #expect(restoredQuote.location == "p. 88")
        #expect(restoredQuote.note == sentinelQuoteNote)

        let restoredAskThreads = try readContext.fetch(FetchDescriptor<LocalAskNoteThread>())
        let restoredAskThread = try #require(restoredAskThreads.first(where: { $0.id == askThreadID }))
        #expect(restoredAskThread.userBookID == bookID)
        #expect(restoredAskThread.title == sentinelAskThreadTitle)

        let restoredAskMessages = try readContext.fetch(FetchDescriptor<LocalAskNoteMessage>())
        let restoredAskQuestion = try #require(restoredAskMessages.first(where: { $0.id == askQuestionID }))
        #expect(restoredAskQuestion.threadID == askThreadID)
        #expect(restoredAskQuestion.role == .user)
        #expect(restoredAskQuestion.text == sentinelAskQuestion)
        let restoredAskAnswer = try #require(restoredAskMessages.first(where: { $0.id == askAnswerID }))
        #expect(restoredAskAnswer.threadID == askThreadID)
        #expect(restoredAskAnswer.role == .assistant)
        #expect(restoredAskAnswer.text == sentinelAskAnswer)
        #expect(restoredAskAnswer.directQuotes == [AskBookNotesQuote(noteID: textNoteID, quote: sentinelAskQuote)])
        #expect(restoredAskAnswer.relatedNoteIDs == [textNoteID])

        let restoredProfile = try #require(try readContext.fetch(FetchDescriptor<LocalReaderProfile>()).first)
        #expect(restoredProfile.displayName == sentinelProfileName)
        #expect(restoredProfile.bio == sentinelPolishNote)

        // Decrypt all three uploaded .enc blobs on Device B and confirm byte-for-byte match with raw inputs.
        let coverBlobID = try #require(restoredBook.customCoverBlobID)
        let avatarBlobID = try #require(restoredProfile.avatarBlobID)
        let blobExpectations: [(id: String, name: String, expected: Data)] = [
            (voiceBlobID, "voice.m4a", rawM4AData),
            (coverBlobID, "cover.jpg", rawJPEGData),
            (avatarBlobID, "avatar.jpg", rawJPEGData),
        ]
        for expectedBlob in blobExpectations {
            let entry = try #require(capturedBlobs.first(where: { $0.key.contains(expectedBlob.id) }))
            let encURL = tempDir.appending(path: "restored-\(expectedBlob.name).enc")
            let decURL = tempDir.appending(path: "restored-\(expectedBlob.name)")
            try entry.value.data.write(to: encURL)
            try VaultCrypto.decryptBlobFile(
                from: encURL,
                to: decURL,
                masterKey: restoredMasterKey,
                userID: Self.userID,
                blobID: expectedBlob.id
            )
            let decrypted = try Data(contentsOf: decURL)
            #expect(decrypted == expectedBlob.expected)
        }
    }
}
