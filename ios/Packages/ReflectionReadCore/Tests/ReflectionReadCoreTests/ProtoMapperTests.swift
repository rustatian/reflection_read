import Foundation
import ReflectionReadCore
import ReflectionReadProto
import SwiftProtobuf
import Testing

struct ProtoMapperTests {
    @Test
    func mapsAuthSessionAndAccountMetadataProfileFields() throws {
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let consentAt = Date(timeIntervalSince1970: 1_799_000_000)
        let expiresAt = Date(timeIntervalSince1970: 1_802_000_000)

        var entitlement = Reflectionread_V1_EntitlementSummary()
        entitlement.tier = .pro
        entitlement.status = .active
        entitlement.expiresAt = Google_Protobuf_Timestamp(date: expiresAt)
        entitlement.willRenew = true

        var quota = Reflectionread_V1_QuotaSummary()
        quota.voiceMinutesUsed = 4.5
        quota.voiceMinutesLimit = 120
        quota.reflectionsUsed = 7
        quota.reflectionsLimit = 30
        quota.insightsUsed = 3
        quota.insightsLimit = 30

        var profile = Reflectionread_V1_UserProfile()
        profile.id = "01950000-0000-7000-8000-000000000001"
        profile.aiConsentAt = Google_Protobuf_Timestamp(date: consentAt)
        profile.entitlement = entitlement
        profile.quota = quota
        profile.updatedAt = Google_Protobuf_Timestamp(date: receivedAt)

        var session = Reflectionread_V1_AuthSession()
        session.accessToken = "jwt-access-token"
        session.refreshToken = "opaque-refresh-token-123456"
        session.expiresIn = 900
        session.user = profile

        let mapped = try ProtoMapper.mapSession(session, receivedAt: receivedAt)

        #expect(mapped.tokens.accessToken == "jwt-access-token")
        #expect(mapped.tokens.refreshToken == "opaque-refresh-token-123456")
        #expect(mapped.tokens.accessTokenExpiresAt == receivedAt.addingTimeInterval(900))
        #expect(mapped.profile.id == "01950000-0000-7000-8000-000000000001")
        #expect(mapped.profile.hasAIConsent == true)
        #expect(mapped.profile.aiConsentAt == consentAt)
        #expect(mapped.profile.entitlement.isActivePro(at: receivedAt) == true)
        #expect(mapped.profile.quota.voiceMinutesUsed == 4.5)
        #expect(mapped.profile.quota.voiceMinutesLimit == 120)
        #expect(mapped.profile.quota.reflectionsUsed == 7)
        #expect(mapped.profile.quota.reflectionsLimit == 30)
        #expect(mapped.profile.quota.insightsUsed == 3)
        #expect(mapped.profile.quota.insightsLimit == 30)
        #expect(mapped.profile.updatedAt == receivedAt)
    }

    @Test
    func rejectsIncompleteAuthSession() {
        var session = Reflectionread_V1_AuthSession()
        session.accessToken = "jwt-only"

        let error = #expect(throws: AuthError.self) {
            _ = try ProtoMapper.mapSession(session)
        }
        #expect(error == .unavailable("Received an incomplete session from the server."))
    }

    @Test
    func mapsPushAndPullEncryptedRecordResponses() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_200)
        let ciphertext = Data(repeating: 0xAB, count: 64)

        var record = Reflectionread_V1_EncryptedRecord()
        record.recordID = "01950000-0000-7000-8000-000000000010"
        record.version = 3
        record.ciphertext = ciphertext
        record.updatedAt = Google_Protobuf_Timestamp(date: now)
        record.syncSeq = 91

        var conflict = Reflectionread_V1_RecordConflict()
        conflict.recordID = "01950000-0000-7000-8000-000000000011"
        conflict.serverRecord = record

        var pushResp = Reflectionread_V1_PushRecordsResponse()
        pushResp.nextCursor = 91
        pushResp.committed = [record]
        pushResp.conflicts = [conflict]
        pushResp.serverTime = Google_Protobuf_Timestamp(date: now)

        let mappedPush = try SyncProtoMapper.mapPushRecordsResponse(pushResp)
        #expect(mappedPush.nextCursor == 91)
        #expect(mappedPush.committed.count == 1)
        #expect(mappedPush.committed[0].version == 3)
        #expect(mappedPush.committed[0].ciphertext == ciphertext)
        #expect(mappedPush.conflicts.count == 1)
        #expect(mappedPush.conflicts[0].recordID == "01950000-0000-7000-8000-000000000011")

        var pullResp = Reflectionread_V1_PullRecordsResponse()
        pullResp.nextCursor = 91
        pullResp.hasMore_p = true
        pullResp.serverTime = Google_Protobuf_Timestamp(date: now)
        pullResp.records = [record]

        let mappedPull = SyncProtoMapper.mapPullRecordsResponse(pullResp)
        #expect(mappedPull.nextCursor == 91)
        #expect(mappedPull.hasMore == true)
        #expect(mappedPull.records.count == 1)
        #expect(mappedPull.records[0].syncSeq == 91)
    }

    @Test
    func mapsBlobDownloadURLAndRejectsMalformedURL() throws {
        let expiresAt = Date(timeIntervalSince1970: 1_800_000_900)
        var valid = Reflectionread_V1_GetBlobDownloadURLResponse()
        valid.downloadURL = "https://storage.googleapis.com/bucket/users/u1/blobs/b1.enc?sig=1"
        valid.expiresAt = Google_Protobuf_Timestamp(date: expiresAt)

        let mapped = try SyncProtoMapper.mapBlobDownloadURL(valid)
        #expect(mapped.downloadURL.absoluteString == valid.downloadURL)
        #expect(mapped.expiresAt == expiresAt)

        var invalid = Reflectionread_V1_GetBlobDownloadURLResponse()
        invalid.downloadURL = ""
        let error = #expect(throws: APIError.self) {
            _ = try SyncProtoMapper.mapBlobDownloadURL(invalid)
        }
        #expect(error == .unavailable("Received an invalid download URL from the server."))
    }

    @Test
    func mapsGenerateReflectQuestionRequestResponseAndTimeoutFloor() throws {
        let noteDate = Date(timeIntervalSince1970: 1_800_000_500)
        let answerDate = Date(timeIntervalSince1970: 1_800_000_600)

        let input = GenerateReflectQuestionInput(
            bookTitle: "The Culture Code",
            bookAuthor: "Daniel Coyle",
            notes: [
                StatelessBookNoteInput(id: "n-voice", kind: .voice, content: "Voice note", createdAt: noteDate),
                StatelessBookNoteInput(id: "n-text", kind: .text, content: "Text note", createdAt: nil),
            ],
            previousQuestions: ["Old Q?"],
            priorAnswers: [
                StatelessReflectAnswerInput(id: "a-1", question: "Q1?", answer: "A1", answeredAt: answerDate),
                StatelessReflectAnswerInput(id: "a-2", question: "Q2?", answer: "A2", answeredAt: nil),
            ]
        )

        let req = SyncProtoMapper.toProtoGenerateReflectQuestionRequest(input)
        #expect(req.bookTitle == "The Culture Code")
        #expect(req.bookAuthor == "Daniel Coyle")
        #expect(req.notes.count == 2)
        #expect(req.notes[0].kind == .voice)
        #expect(req.notes[0].hasCreatedAt == true)
        #expect(req.notes[0].createdAt.date == noteDate)
        #expect(req.notes[1].kind == .text)
        #expect(req.notes[1].hasCreatedAt == false)
        #expect(req.previousQuestions == ["Old Q?"])
        #expect(req.priorAnswers.count == 2)
        #expect(req.priorAnswers[0].hasAnsweredAt == true)
        #expect(req.priorAnswers[0].answeredAt.date == answerDate)
        #expect(req.priorAnswers[1].hasAnsweredAt == false)

        var insufficient = Reflectionread_V1_GenerateReflectQuestionResponse()
        insufficient.insufficientNotes = true
        insufficient.question = "Ignored"
        insufficient.relatedNoteIds = ["n-voice"]
        let mappedInsufficient = try SyncProtoMapper.mapGenerateReflectQuestionResponse(insufficient)
        #expect(
            mappedInsufficient == ReflectQuestionResult(question: "", relatedNoteIDs: [], insufficientNotes: true)
        )

        var blank = Reflectionread_V1_GenerateReflectQuestionResponse()
        blank.insufficientNotes = false
        blank.question = "   \n "
        let blankError = #expect(throws: APIError.self) {
            _ = try SyncProtoMapper.mapGenerateReflectQuestionResponse(blank)
        }
        #expect(blankError == .unavailable("Received an empty reflection question from the server."))

        var valid = Reflectionread_V1_GenerateReflectQuestionResponse()
        valid.question = "  What changed your mind?  "
        valid.relatedNoteIds = ["n-voice"]
        let mappedValid = try SyncProtoMapper.mapGenerateReflectQuestionResponse(valid)
        #expect(
            mappedValid
                == ReflectQuestionResult(
                    question: "What changed your mind?",
                    relatedNoteIDs: ["n-voice"],
                    insufficientNotes: false
                )
        )

        #expect(GRPCAPIClient.reflectQuestionTimeout(base: .seconds(15)) == .seconds(50))
        #expect(GRPCAPIClient.reflectQuestionTimeout(base: .seconds(75)) == .seconds(75))
    }

    @Test
    func mapsSuggestActionOptionsRequestResponseAndTimeoutFloor() throws {
        let input = SuggestActionOptionsInput(
            profile: StatelessReaderProfileInput(
                displayName: "Ada",
                roleHeadline: "Engineer",
                bio: "Reads systems books.",
                focusSkills: ["Leadership"]
            ),
            bookTitle: "The Culture Code",
            bookAuthor: "Daniel Coyle",
            notes: [StatelessBookNoteInput(id: "n1", kind: .voice, content: "Safe groups listen.", createdAt: nil)],
            reflectAnswers: [
                StatelessReflectAnswerInput(id: "a1", question: "Why?", answer: "Trust.", answeredAt: nil)
            ],
            existingActions: ["Existing step"]
        )
        let protoReq = SyncProtoMapper.toProtoSuggestActionOptionsRequest(input)
        #expect(protoReq.profile.displayName == "Ada")
        #expect(protoReq.profile.roleHeadline == "Engineer")
        #expect(protoReq.profile.bio == "Reads systems books.")
        #expect(protoReq.profile.focusSkills == ["Leadership"])
        #expect(protoReq.bookTitle == "The Culture Code")
        #expect(protoReq.bookAuthor == "Daniel Coyle")
        try #require(protoReq.notes.count == 1)
        #expect(protoReq.notes[0].id == "n1")
        #expect(protoReq.notes[0].kind == .voice)
        #expect(protoReq.notes[0].content == "Safe groups listen.")
        #expect(protoReq.notes[0].hasCreatedAt == false)
        try #require(protoReq.reflectAnswers.count == 1)
        #expect(protoReq.reflectAnswers[0].id == "a1")
        #expect(protoReq.reflectAnswers[0].question == "Why?")
        #expect(protoReq.reflectAnswers[0].answer == "Trust.")
        #expect(protoReq.reflectAnswers[0].hasAnsweredAt == false)
        #expect(protoReq.existingActions == ["Existing step"])

        var insufficient = Reflectionread_V1_SuggestActionOptionsResponse()
        insufficient.insufficientNotes = true
        insufficient.options = ["Ignored"]
        #expect(
            try SyncProtoMapper.mapSuggestActionOptionsResponse(insufficient)
                == ActionOptionsResult(options: [], insufficientNotes: true)
        )

        var blank = Reflectionread_V1_SuggestActionOptionsResponse()
        blank.options = ["   ", "\n"]
        let blankError = #expect(throws: APIError.self) {
            _ = try SyncProtoMapper.mapSuggestActionOptionsResponse(blank)
        }
        #expect(blankError == .unavailable("Received no action suggestions from the server."))

        var valid = Reflectionread_V1_SuggestActionOptionsResponse()
        valid.options = ["  One  ", "one", "Two", "Three", "Four"]
        #expect(
            try SyncProtoMapper.mapSuggestActionOptionsResponse(valid)
                == ActionOptionsResult(options: ["One", "Two", "Three"], insufficientNotes: false)
        )

        #expect(GRPCAPIClient.suggestActionOptionsTimeout(base: .seconds(15)) == .seconds(50))
        #expect(GRPCAPIClient.suggestActionOptionsTimeout(base: .seconds(80)) == .seconds(80))
    }
}
