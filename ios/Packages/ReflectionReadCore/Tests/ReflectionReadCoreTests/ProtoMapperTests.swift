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
}
