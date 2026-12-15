import Foundation
import ReflectionReadProto
import SwiftProtobuf

public enum SyncProtoMapper: Sendable {
    public static func mapSignedUpload(_ proto: Reflectionread_V1_SignedUpload) throws(APIError) -> SignedUploadInfo {
        guard let url = URL(string: proto.uploadURL) else {
            throw .unavailable("Received an invalid upload URL from the server.")
        }
        return SignedUploadInfo(
            objectKey: proto.objectKey,
            uploadURL: url,
            uploadHeaders: proto.uploadHeaders,
            expiresAt: proto.hasExpiresAt ? proto.expiresAt.date : .distantPast,
            maxBytes: proto.maxBytes
        )
    }

    public static func toProtoPushRecordItem(_ item: PushRecordItemDTO) -> Reflectionread_V1_PushRecordItem {
        Reflectionread_V1_PushRecordItem.with {
            $0.recordID = item.recordID
            $0.expectedVersion = item.expectedVersion
            $0.version = item.version
            $0.ciphertext = item.ciphertext
            $0.deleted = item.deleted
        }
    }

    public static func mapEncryptedRecord(_ proto: Reflectionread_V1_EncryptedRecord) -> EncryptedRecordDTO {
        EncryptedRecordDTO(
            recordID: proto.recordID,
            version: proto.version,
            ciphertext: proto.ciphertext,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapRecordConflict(_ proto: Reflectionread_V1_RecordConflict) throws(APIError)
        -> RecordConflictDTO
    {
        guard proto.hasServerRecord else {
            throw .unavailable("Received an incomplete record conflict from the server.")
        }
        return RecordConflictDTO(
            recordID: proto.recordID,
            serverRecord: mapEncryptedRecord(proto.serverRecord)
        )
    }

    public static func mapPushRecordsResponse(_ proto: Reflectionread_V1_PushRecordsResponse) throws(APIError)
        -> PushRecordsResultDTO
    {
        let conflicts = try proto.conflicts.map(mapRecordConflict)
        return PushRecordsResultDTO(
            nextCursor: proto.nextCursor,
            committed: proto.committed.map(mapEncryptedRecord),
            conflicts: conflicts,
            serverTime: proto.hasServerTime ? proto.serverTime.date : Date()
        )
    }

    public static func mapPullRecordsResponse(_ proto: Reflectionread_V1_PullRecordsResponse) -> PullRecordsPageDTO {
        PullRecordsPageDTO(
            nextCursor: proto.nextCursor,
            hasMore: proto.hasMore_p,
            serverTime: proto.hasServerTime ? proto.serverTime.date : Date(),
            records: proto.records.map(mapEncryptedRecord),
            profile: proto.hasProfile ? ProtoMapper.mapProfile(proto.profile) : nil,
            entitlement: proto.hasEntitlement ? ProtoMapper.mapEntitlement(proto.entitlement) : nil
        )
    }

    public static func mapBlobDownloadURL(_ proto: Reflectionread_V1_GetBlobDownloadURLResponse) throws(APIError)
        -> SignedBlobDownloadURL
    {
        guard let url = URL(string: proto.downloadURL) else {
            throw .unavailable("Received an invalid download URL from the server.")
        }
        return SignedBlobDownloadURL(
            downloadURL: url,
            expiresAt: proto.hasExpiresAt ? proto.expiresAt.date : .distantPast
        )
    }

    public static func mapBookSearchItem(_ proto: Reflectionread_V1_BookSearchItem) -> BookSearchItemDTO {
        BookSearchItemDTO(
            catalogBookID: proto.catalogBookID,
            isbn13: proto.hasIsbn13 ? proto.isbn13 : nil,
            isbn10: proto.hasIsbn10 ? proto.isbn10 : nil,
            title: proto.title,
            author: proto.author,
            publishedYear: proto.hasPublishedYear ? Int(proto.publishedYear) : nil,
            pageCount: proto.hasPageCount ? Int(proto.pageCount) : nil,
            coverURL: proto.hasCoverURL ? URL(string: proto.coverURL) : nil,
            suggestedSkills: proto.suggestedSkills
        )
    }

    public static func toProtoInsightsPeriod(_ value: InsightsPeriodValue) -> Reflectionread_V1_InsightsPeriod {
        switch value {
        case .unspecified: .unspecified
        case .threeMonths: .threeMonths
        case .year: .year
        case .all: .all
        }
    }
}
