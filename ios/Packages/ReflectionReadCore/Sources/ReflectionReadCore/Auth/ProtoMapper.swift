import Foundation
import ReflectionReadProto
import SwiftProtobuf

public enum ProtoMapper: Sendable {
    public static func mapSession(
        _ proto: Reflectionread_V1_AuthSession,
        receivedAt: Date = Date()
    ) throws(AuthError) -> AuthSessionResult {
        guard !proto.accessToken.isEmpty, !proto.refreshToken.isEmpty, proto.hasUser else {
            throw .unavailable("Received an incomplete session from the server.")
        }

        let expiresIn = max(Int(proto.expiresIn), 60)
        let tokens = AuthTokens(
            accessToken: proto.accessToken,
            refreshToken: proto.refreshToken,
            accessTokenExpiresAt: receivedAt.addingTimeInterval(TimeInterval(expiresIn))
        )
        return AuthSessionResult(
            tokens: tokens,
            profile: mapProfile(proto.user)
        )
    }

    public static func mapProfile(_ proto: Reflectionread_V1_UserProfile) -> ReaderProfile {
        ReaderProfile(
            id: proto.id,
            displayName: proto.displayName,
            roleHeadline: proto.hasRoleHeadline ? proto.roleHeadline : nil,
            bio: proto.hasBio ? proto.bio : nil,
            avatarURL: proto.hasAvatarURL ? URL(string: proto.avatarURL) : nil,
            focusSkills: proto.focusSkills.map(mapSkill),
            aiConsentAt: proto.hasAiConsentAt ? proto.aiConsentAt.date : nil,
            entitlement: mapEntitlement(proto.entitlement),
            quota: mapQuota(proto.quota),
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast
        )
    }

    public static func mapSkill(_ proto: Reflectionread_V1_UserSkill) -> UserSkillInfo {
        UserSkillInfo(
            id: proto.id,
            name: proto.name,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapEntitlement(_ proto: Reflectionread_V1_EntitlementSummary) -> EntitlementInfo {
        EntitlementInfo(
            tier: mapTier(proto.tier),
            status: mapStatus(proto.status),
            expiresAt: proto.hasExpiresAt ? proto.expiresAt.date : nil,
            willRenew: proto.willRenew,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast
        )
    }

    public static func mapQuota(_ proto: Reflectionread_V1_QuotaSummary) -> QuotaInfo {
        QuotaInfo(
            voiceMinutesUsed: proto.voiceMinutesUsed,
            voiceMinutesLimit: Int(proto.voiceMinutesLimit),
            reflectionsUsed: Int(proto.reflectionsUsed),
            reflectionsLimit: Int(proto.reflectionsLimit),
            periodResetsAt: proto.hasPeriodResetsAt ? proto.periodResetsAt.date : .distantFuture
        )
    }

    public static func mapDataExport(
        _ proto: Reflectionread_V1_ExportMyDataResponse
    ) throws(APIError) -> DataExportArchive {
        guard !proto.jsonData.isEmpty else {
            throw .unavailable("Received an empty data export from the server.")
        }
        let trimmedFilename = proto.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = trimmedFilename.isEmpty ? "reflection-read-export.json" : trimmedFilename
        return DataExportArchive(
            jsonData: proto.jsonData,
            filename: filename,
            exportedAt: proto.hasExportedAt ? proto.exportedAt.date : Date(),
            schemaVersion: proto.schemaVersion
        )
    }

    public static func mapVault(_ proto: Reflectionread_V1_UserVault) throws(APIError) -> UserVaultInfo {
        guard proto.vaultVersion >= 1,
              proto.recoveryKeyVersion >= 1,
              !proto.kdfID.isEmpty,
              proto.recoverySalt.count == VaultCrypto.saltByteCount,
              !proto.wrappedMasterKey.isEmpty else {
            throw .unavailable("Received incomplete vault metadata from the server.")
        }
        return UserVaultInfo(
            vaultVersion: proto.vaultVersion,
            kdfID: proto.kdfID,
            recoverySalt: proto.recoverySalt,
            wrappedMasterKey: proto.wrappedMasterKey,
            recoveryKeyVersion: proto.recoveryKeyVersion,
            createdAt: proto.hasCreatedAt ? proto.createdAt.date : .distantPast,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast
        )
    }

    private static func mapTier(_ proto: Reflectionread_V1_SubscriptionTier) -> SubscriptionTier {
        switch proto {
        case .free: .free
        case .pro: .pro
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    private static func mapStatus(_ proto: Reflectionread_V1_EntitlementStatus) -> EntitlementStatus {
        switch proto {
        case .active: .active
        case .gracePeriod: .gracePeriod
        case .expired: .expired
        case .revoked: .revoked
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }
}
