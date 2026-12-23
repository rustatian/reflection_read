import Foundation
import ReflectionReadCore
import Testing

@Suite("Encrypted Record Envelope Codec")
struct EncryptedRecordCodecTests {
    private static let userID = "01950000-0000-7000-8000-000000000099"
    private static let recordID = "01950000-0000-7000-8000-000000000001"
    private static let masterKey = Data((0..<32).map(UInt8.init))
    private static let timestamp = Date(timeIntervalSince1970: 1_800_000_123.5)

    struct RoundTripCase: Sendable, CustomTestStringConvertible {
        let name: String
        let envelope: EncryptedRecordEnvelope

        var testDescription: String { name }
    }

    private static let roundTripCases: [RoundTripCase] = [
        RoundTripCase(
            name: "book payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .book,
                updatedAt: timestamp,
                payload: .book(
                    BookRecordPayload(
                        id: recordID,
                        catalogBookID: "cat-1",
                        title: "Atomic Habits",
                        author: "James Clear",
                        publishedYear: 2018,
                        pageCount: 320,
                        currentPage: 160,
                        progressPercent: 50,
                        statusRaw: ReadingStatusValue.reading.rawValue,
                        coverURLString: "https://covers.example/1.jpg",
                        customCoverBlobID: "01950000-0000-7000-8000-000000000991",
                        skillNames: ["Habits", "Focus"],
                        startedAt: timestamp,
                        finishedAt: nil,
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "note payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .note,
                updatedAt: timestamp,
                payload: .note(
                    NoteRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        kindRaw: NoteKindValue.voice.rawValue,
                        content: "Small habits compound daily.",
                        aiSummary: "Habits compound over time.",
                        waveformPeaks: [0.1, 0.5, 0.9],
                        audioDurationSec: 42,
                        audioSizeBytes: 120_000,
                        audioBlobID: "01950000-0000-7000-8000-000000000992",
                        transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                        transcriptionError: nil,
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "quote payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .quote,
                updatedAt: timestamp,
                payload: .quote(
                    QuoteRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        text: "Generosity creates value not only for others, but also for ourselves.",
                        location: "p. 112",
                        note: "Core thesis of Chapter 4",
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "ask note thread payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .askNoteThread,
                updatedAt: timestamp,
                payload: .askNoteThread(
                    AskNoteThreadRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        title: "Boundaries in Give and Take",
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "ask note message user payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: timestamp,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        threadID: "01950000-0000-7000-8000-000000000090",
                        roleRaw: ChatRoleValue.user.rawValue,
                        text: "What did I say about setting boundaries?",
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "ask note message assistant payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .askNoteMessage,
                updatedAt: timestamp,
                payload: .askNoteMessage(
                    AskNoteMessageRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        threadID: "01950000-0000-7000-8000-000000000090",
                        roleRaw: ChatRoleValue.assistant.rawValue,
                        text: "You noted setting boundaries prevents burnout.",
                        directQuotes: [
                            AskBookNotesQuote(
                                noteID: "01950000-0000-7000-8000-000000000011",
                                quote: "Giving without boundaries can lead to burnout."
                            )
                        ],
                        relatedNoteIDs: ["01950000-0000-7000-8000-000000000011"],
                        insufficientNotes: true,
                        createdAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "reflection payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .reflection,
                updatedAt: timestamp,
                payload: .reflection(
                    ReflectionRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        version: 2,
                        statusRaw: ReflectionStatusValue.ready.rawValue,
                        whatStayed: "Systems over goals.",
                        whereStuck: "Motion vs action.",
                        ahaMoments: "Identity drives repetition.",
                        personalConnections: "Morning coffee routine.",
                        summaryShort: "Build systems, not goals.",
                        usesStructuredThemes: true,
                        themes: [
                            ReflectionTheme(
                                id: "01950000-0000-7000-8000-000000000030",
                                title: "Systems",
                                headline: "Daily systems outlast goals.",
                                explanation: "Focus on cues and friction.",
                                sourceNoteIDs: ["01950000-0000-7000-8000-000000000040"]
                            )
                        ],
                        personalConnectionsAnswerID: "01950000-0000-7000-8000-000000000050",
                        sourceNoteFingerprints: ["01950000-0000-7000-8000-000000000040": "abc123"],
                        stale: true,
                        generatedAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "action payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .action,
                updatedAt: timestamp,
                payload: .action(
                    ActionRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        reflectionID: "01950000-0000-7000-8000-000000000020",
                        text: "Read 10 pages after breakfast",
                        isCompleted: true,
                        completedAt: timestamp,
                        isUserEdited: true,
                        confirmationStateRaw: ActionConfirmationState.confirmed.rawValue,
                        sortOrder: 1
                    )
                )
            )
        ),
        RoundTripCase(
            name: "reflect answer payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .reflectAnswer,
                updatedAt: timestamp,
                payload: .reflectAnswer(
                    ReflectAnswerRecordPayload(
                        id: recordID,
                        userBookID: "01950000-0000-7000-8000-000000000010",
                        question: "How do you invite dissent?",
                        answer: "Ask everyone to write notes first.",
                        relatedNoteIDs: ["01950000-0000-7000-8000-000000000040"],
                        answeredAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "insight snapshot payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .insightSnapshot,
                updatedAt: timestamp,
                payload: .insightSnapshot(
                    InsightSnapshotRecordPayload(
                        id: recordID,
                        periodRaw: InsightsPeriodValue.year.rawValue,
                        statusRaw: InsightSnapshotStatusValue.ready.rawValue,
                        keyInsight: "Strong shift toward systems thinking.",
                        generatedAt: timestamp
                    )
                )
            )
        ),
        RoundTripCase(
            name: "profile payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .profile,
                updatedAt: timestamp,
                payload: .profile(
                    ProfileRecordPayload(
                        displayName: "Olga",
                        roleHeadline: "People Leader",
                        bio: "Non-fiction reader",
                        avatarBlobID: "01950000-0000-7000-8000-000000000993",
                        focusSkillNames: ["Leadership", "Habits"]
                    )
                )
            )
        ),
        RoundTripCase(
            name: "skill payload",
            envelope: EncryptedRecordEnvelope(
                entityType: .skill,
                updatedAt: timestamp,
                payload: .skill(SkillRecordPayload(id: recordID, name: "Systems Thinking"))
            )
        ),
        RoundTripCase(
            name: "tombstone envelope omits plaintext payload",
            envelope: EncryptedRecordEnvelope.tombstone(entityType: .note, deletedAt: timestamp)
        ),
    ]

    @Test(arguments: roundTripCases)
    func encryptsAndDecryptsAllEntityEnvelopes(_ testCase: RoundTripCase) throws {
        let ciphertext = try testCase.envelope.encrypt(
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        #expect(ciphertext.count >= 61)
        #expect(ciphertext.count <= EncryptedRecordEnvelope.maxCiphertextBytes)

        let decrypted = try EncryptedRecordEnvelope.decrypt(
            ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        #expect(decrypted == testCase.envelope)
    }

    @Test("Rejects decryption when version, recordID, or masterKey mismatches AAD")
    func rejectsMismatchedAADOrKey() throws {
        let envelope = EncryptedRecordEnvelope(
            entityType: .skill,
            updatedAt: Self.timestamp,
            payload: .skill(SkillRecordPayload(id: Self.recordID, name: "Private Skill"))
        )
        let ciphertext = try envelope.encrypt(
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 2
        )

        #expect(throws: APIError.self) {
            _ = try EncryptedRecordEnvelope.decrypt(
                ciphertext,
                masterKey: Self.masterKey,
                userID: Self.userID,
                recordID: Self.recordID,
                version: 3
            )
        }

        let wrongKey = Data(repeating: 0xFF, count: 32)
        #expect(throws: APIError.self) {
            _ = try EncryptedRecordEnvelope.decrypt(
                ciphertext,
                masterKey: wrongKey,
                userID: Self.userID,
                recordID: Self.recordID,
                version: 2
            )
        }
    }

    @Test("Decodes unknown future entity types safely without throwing")
    func decodesUnknownFutureEntityTypeSafely() throws {
        let futureJSON = Data(
            #"{"schema_version":2,"entity_type":"future_widget","updated_at":"2026-12-05T12:00:00.000Z","payload":{"foo":"bar"}}"#
                .utf8)
        let ciphertext = try VaultCrypto.encryptRecord(
            futureJSON,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )

        let decoded = try EncryptedRecordEnvelope.decrypt(
            ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        #expect(decoded.entityType == nil)
        #expect(decoded.entityTypeRaw == "future_widget")
        #expect(decoded.payload == .unknown)
    }

    @Test("Rejects oversized record exceeding 256 KiB ciphertext cap")
    func rejectsOversizedRecord() {
        let hugeNote = EncryptedRecordEnvelope(
            entityType: .note,
            updatedAt: Self.timestamp,
            payload: .note(
                NoteRecordPayload(
                    id: Self.recordID,
                    userBookID: "01950000-0000-7000-8000-000000000010",
                    kindRaw: NoteKindValue.text.rawValue,
                    content: String(repeating: "a", count: 270_000),
                    transcriptionStatusRaw: TranscriptionStatusValue.ready.rawValue,
                    createdAt: Self.timestamp
                )
            )
        )
        let error = #expect(throws: APIError.self) {
            _ = try hugeNote.encrypt(
                masterKey: Self.masterKey,
                userID: Self.userID,
                recordID: Self.recordID,
                version: 1
            )
        }
        if case .invalidArgument = error {
            // Expected oversized validation error.
        } else {
            Issue.record("Expected invalidArgument error, got \(String(describing: error))")
        }
    }

    @Test("Decodes legacy note payload lacking ai_summary as nil")
    func decodesLegacyNotePayloadWithoutAISummary() throws {
        let legacyJSON = Data(
            #"{"schema_version":1,"entity_type":"note","updated_at":"2026-12-05T12:00:00.000Z","payload":{"id":"01950000-0000-7000-8000-000000000003","user_book_id":"01950000-0000-7000-8000-000000000010","kind":"text","content":"Legacy note text","waveform_peaks":[],"transcription_status":"ready","created_at":"2026-12-05T12:00:00.000Z"}}"#
                .utf8)
        let ciphertext = try VaultCrypto.encryptRecord(
            legacyJSON,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )

        let decoded = try EncryptedRecordEnvelope.decrypt(
            ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        guard case let .note(payload) = decoded.payload else {
            Issue.record("Expected note payload")
            return
        }
        #expect(payload.content == "Legacy note text")
        #expect(payload.aiSummary == nil)
    }

    @Test("Decodes legacy ask_note_message payload lacking thread_id as nil")
    func decodesLegacyAskNoteMessagePayloadWithoutThreadID() throws {
        let legacyJSON = Data(
            #"{"schema_version":1,"entity_type":"ask_note_message","updated_at":"2026-12-16T10:00:00.000Z","payload":{"id":"01950000-0000-7000-8000-000000000004","user_book_id":"01950000-0000-7000-8000-000000000010","role":"user","text":"Legacy question","direct_quotes":[],"related_note_ids":[],"insufficient_notes":false,"created_at":"2026-12-16T10:00:00.000Z"}}"#
                .utf8)
        let ciphertext = try VaultCrypto.encryptRecord(
            legacyJSON,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )

        let decoded = try EncryptedRecordEnvelope.decrypt(
            ciphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        guard case let .askNoteMessage(payload) = decoded.payload else {
            Issue.record("Expected ask_note_message payload")
            return
        }
        #expect(payload.text == "Legacy question")
        #expect(payload.threadID == nil)
    }

    @Test("Decodes legacy V6 reflection and action payloads lacking V7 optional fields as nil")
    func decodesLegacyV6ReflectionAndActionPayloads() throws {
        let legacyReflectionJSON = Data(
            #"{"schema_version":1,"entity_type":"reflection","updated_at":"2026-12-16T10:00:00.000Z","payload":{"id":"01950000-0000-7000-8000-000000000005","user_book_id":"01950000-0000-7000-8000-000000000010","version":1,"status":"ready","what_stayed":"Legacy theme text","summary_short":"Summary"}}"#
                .utf8)
        let reflectionCiphertext = try VaultCrypto.encryptRecord(
            legacyReflectionJSON,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        let decodedReflection = try EncryptedRecordEnvelope.decrypt(
            reflectionCiphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        guard case let .reflection(reflectionPayload) = decodedReflection.payload else {
            Issue.record("Expected reflection payload")
            return
        }
        #expect(reflectionPayload.usesStructuredThemes == nil)
        #expect(reflectionPayload.themes == nil)
        #expect(reflectionPayload.personalConnectionsAnswerID == nil)
        #expect(reflectionPayload.sourceNoteFingerprints == nil)
        #expect(reflectionPayload.stale == nil)

        let legacyActionJSON = Data(
            #"{"schema_version":1,"entity_type":"action","updated_at":"2026-12-16T10:00:00.000Z","payload":{"id":"01950000-0000-7000-8000-000000000006","user_book_id":"01950000-0000-7000-8000-000000000010","text":"Legacy task","is_completed":false,"is_user_edited":false,"sort_order":0}}"#
                .utf8)
        let actionCiphertext = try VaultCrypto.encryptRecord(
            legacyActionJSON,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        let decodedAction = try EncryptedRecordEnvelope.decrypt(
            actionCiphertext,
            masterKey: Self.masterKey,
            userID: Self.userID,
            recordID: Self.recordID,
            version: 1
        )
        guard case let .action(actionPayload) = decodedAction.payload else {
            Issue.record("Expected action payload")
            return
        }
        #expect(actionPayload.text == "Legacy task")
        #expect(actionPayload.confirmationStateRaw == nil)
    }
}
