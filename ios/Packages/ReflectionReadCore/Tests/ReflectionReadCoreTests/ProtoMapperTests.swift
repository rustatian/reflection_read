import Foundation
import ReflectionReadCore
import ReflectionReadProto
import SwiftProtobuf
import Testing

struct ProtoMapperTests {
    @Test
    func mapsAuthSessionAndProfileFields() throws {
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let consentAt = Date(timeIntervalSince1970: 1_799_000_000)
        let expiresAt = Date(timeIntervalSince1970: 1_802_000_000)

        var skill = Reflectionread_V1_UserSkill()
        skill.id = "01950000-0000-7000-8000-000000000010"
        skill.name = "Leadership"
        skill.syncSeq = 42

        var entitlement = Reflectionread_V1_EntitlementSummary()
        entitlement.tier = .pro
        entitlement.status = .active
        entitlement.expiresAt = Google_Protobuf_Timestamp(date: expiresAt)
        entitlement.willRenew = true

        var quota = Reflectionread_V1_QuotaSummary()
        quota.voiceMinutesUsed = 4.5
        quota.voiceMinutesLimit = 300
        quota.reflectionsUsed = 7
        quota.reflectionsLimit = 150

        var profile = Reflectionread_V1_UserProfile()
        profile.id = "01950000-0000-7000-8000-000000000001"
        profile.displayName = "Olga"
        profile.roleHeadline = "HR leader"
        profile.bio = "I read non-fiction books."
        profile.avatarURL = "https://storage.googleapis.com/example/avatar.jpg"
        profile.focusSkills = [skill]
        profile.aiConsentAt = Google_Protobuf_Timestamp(date: consentAt)
        profile.entitlement = entitlement
        profile.quota = quota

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
        #expect(mapped.profile.displayName == "Olga")
        #expect(mapped.profile.roleHeadline == "HR leader")
        #expect(mapped.profile.bio == "I read non-fiction books.")
        #expect(mapped.profile.avatarURL == URL(string: "https://storage.googleapis.com/example/avatar.jpg"))
        #expect(mapped.profile.focusSkills.map(\.name) == ["Leadership"])
        #expect(mapped.profile.hasAIConsent == true)
        #expect(mapped.profile.entitlement.isActivePro(at: receivedAt) == true)
        #expect(mapped.profile.quota.voiceMinutesUsed == 4.5)
        #expect(mapped.profile.quota.voiceMinutesLimit == 300)
        #expect(mapped.profile.quota.reflectionsUsed == 7)
        #expect(mapped.profile.quota.reflectionsLimit == 150)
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
    func mapsDataExportResponseAndFallsBackWhenFilenameBlank() throws {
        let exportedAt = Date(timeIntervalSince1970: 1_800_000_123)
        let payload = Data(#"{"schema_version":"2026-12-v1"}"#.utf8)

        var full = Reflectionread_V1_ExportMyDataResponse()
        full.jsonData = payload
        full.filename = "reflection-read-export-2026-12-04.json"
        full.exportedAt = Google_Protobuf_Timestamp(date: exportedAt)
        full.schemaVersion = "2026-12-v1"

        let mapped = try ProtoMapper.mapDataExport(full)
        #expect(mapped.jsonData == payload)
        #expect(mapped.filename == "reflection-read-export-2026-12-04.json")
        #expect(mapped.exportedAt == exportedAt)
        #expect(mapped.schemaVersion == "2026-12-v1")

        var blankName = Reflectionread_V1_ExportMyDataResponse()
        blankName.jsonData = payload
        blankName.filename = "   "
        blankName.exportedAt = Google_Protobuf_Timestamp(date: exportedAt)

        let fallback = try ProtoMapper.mapDataExport(blankName)
        #expect(fallback.filename == "reflection-read-export.json")
    }

    @Test
    func rejectsEmptyDataExportPayload() {
        let empty = Reflectionread_V1_ExportMyDataResponse()
        let error = #expect(throws: APIError.self) {
            _ = try ProtoMapper.mapDataExport(empty)
        }
        #expect(error == .unavailable("Received an empty data export from the server."))
    }
}
