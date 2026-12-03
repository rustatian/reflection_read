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

    public static func mapBook(_ proto: Reflectionread_V1_UserBook) -> UserBookDTO {
        UserBookDTO(
            id: proto.id,
            catalogBookID: proto.hasCatalogBookID ? proto.catalogBookID : nil,
            title: proto.title,
            author: proto.author,
            publishedYear: proto.hasPublishedYear ? Int(proto.publishedYear) : nil,
            pageCount: proto.hasPageCount ? Int(proto.pageCount) : nil,
            currentPage: Int(proto.currentPage),
            progressPercent: Int(proto.progressPercent),
            status: mapReadingStatus(proto.status),
            coverURL: proto.hasCoverURL ? URL(string: proto.coverURL) : nil,
            skills: proto.skills.map(ProtoMapper.mapSkill),
            notesCount: Int(proto.notesCount),
            startedAt: proto.hasStartedAt ? proto.startedAt.date : nil,
            finishedAt: proto.hasFinishedAt ? proto.finishedAt.date : nil,
            createdAt: proto.hasCreatedAt ? proto.createdAt.date : .distantPast,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapNote(_ proto: Reflectionread_V1_Note) -> NoteDTO {
        NoteDTO(
            id: proto.id,
            userBookID: proto.userBookID,
            kind: mapNoteKind(proto.kind),
            content: proto.content,
            waveformPeaks: proto.waveformPeaks,
            audioDurationSec: proto.hasAudioDurationSec ? Int(proto.audioDurationSec) : nil,
            audioSizeBytes: proto.hasAudioSizeBytes ? Int(proto.audioSizeBytes) : nil,
            transcriptionStatus: mapTranscriptionStatus(proto.transcriptionStatus),
            transcriptionError: proto.hasTranscriptionError ? proto.transcriptionError : nil,
            createdAt: proto.hasCreatedAt ? proto.createdAt.date : .distantPast,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapReflection(_ proto: Reflectionread_V1_Reflection) -> ReflectionDTO {
        ReflectionDTO(
            id: proto.id,
            userBookID: proto.userBookID,
            version: Int(proto.version),
            status: mapReflectionStatus(proto.status),
            whatStayed: proto.hasWhatStayed ? proto.whatStayed : nil,
            whereStuck: proto.hasWhereStuck ? proto.whereStuck : nil,
            ahaMoments: proto.hasAhaMoments ? proto.ahaMoments : nil,
            personalConnections: proto.hasPersonalConnections ? proto.personalConnections : nil,
            summaryShort: proto.hasSummaryShort ? proto.summaryShort : nil,
            sourceNotesWatermark: proto.sourceNotesWatermark,
            generatedAt: proto.hasGeneratedAt ? proto.generatedAt.date : nil,
            stale: proto.stale,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapAction(_ proto: Reflectionread_V1_ReflectionAction) -> ReflectionActionDTO {
        ReflectionActionDTO(
            id: proto.id,
            userBookID: proto.userBookID,
            reflectionID: proto.hasReflectionID ? proto.reflectionID : nil,
            text: proto.text,
            isCompleted: proto.isCompleted,
            completedAt: proto.hasCompletedAt ? proto.completedAt.date : nil,
            isUserEdited: proto.isUserEdited,
            sortOrder: Int(proto.sortOrder),
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapInsightSnapshot(_ proto: Reflectionread_V1_InsightSnapshot) -> InsightSnapshotDTO {
        InsightSnapshotDTO(
            id: proto.id,
            period: mapInsightsPeriod(proto.period),
            status: mapInsightSnapshotStatus(proto.status),
            keyInsight: proto.hasKeyInsight ? proto.keyInsight : nil,
            generatedAt: proto.hasGeneratedAt ? proto.generatedAt.date : nil,
            updatedAt: proto.hasUpdatedAt ? proto.updatedAt.date : .distantPast,
            deletedAt: proto.hasDeletedAt ? proto.deletedAt.date : nil,
            syncSeq: proto.syncSeq
        )
    }

    public static func mapDeltaPage(_ proto: Reflectionread_V1_PullDeltaResponse) -> DeltaPageDTO {
        DeltaPageDTO(
            nextCursor: proto.nextCursor,
            hasMore: proto.hasMore_p,
            serverTime: proto.hasServerTime ? proto.serverTime.date : Date(),
            books: proto.books.map(mapBook),
            skills: proto.skills.map(ProtoMapper.mapSkill),
            notes: proto.notes.map(mapNote),
            reflections: proto.reflections.map(mapReflection),
            actions: proto.actions.map(mapAction),
            insightSnapshots: proto.insightSnapshots.map(mapInsightSnapshot),
            profile: proto.hasProfile ? ProtoMapper.mapProfile(proto.profile) : nil,
            entitlement: proto.hasEntitlement ? ProtoMapper.mapEntitlement(proto.entitlement) : nil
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

    public static func mapInsightsOverview(_ proto: Reflectionread_V1_GetInsightsResponse) -> InsightsOverviewDTO {
        InsightsOverviewDTO(
            period: mapInsightsPeriod(proto.period),
            year: Int(proto.year),
            totals: InsightsTotalsDTO(
                books: Int(proto.totals.books),
                pages: Int(proto.totals.pages),
                actionsCompleted: Int(proto.totals.actionsCompleted)
            ),
            themes: proto.themes.map { share in
                ThemeShareDTO(
                    skillID: share.skillID,
                    name: share.name,
                    percentage: Int(share.percentage),
                    bookCount: Int(share.bookCount)
                )
            },
            timeline: proto.timeline.map { entry in
                TimelineEntryDTO(
                    year: Int(entry.year),
                    month: Int(entry.month),
                    userBookID: entry.userBookID,
                    title: entry.title,
                    author: entry.author,
                    coverURL: entry.hasCoverURL ? URL(string: entry.coverURL) : nil,
                    skills: entry.skills,
                    status: mapReadingStatus(entry.status),
                    finishedAt: entry.hasFinishedAt ? entry.finishedAt.date : nil
                )
            },
            snapshot: proto.hasSnapshot ? mapInsightSnapshot(proto.snapshot) : nil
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

    public static func toProtoReadingStatus(_ value: ReadingStatusValue) -> Reflectionread_V1_ReadingStatus {
        switch value {
        case .unspecified: .unspecified
        case .reading: .reading
        case .read: .read
        case .wantToRead: .wantToRead
        }
    }

    public static func buildUpdateBookRequest(_ mutation: UpdateBookMutation) -> Reflectionread_V1_UpdateBookRequest {
        Reflectionread_V1_UpdateBookRequest.with {
            $0.id = mutation.id
            if let title = mutation.title { $0.title = title }
            if let author = mutation.author { $0.author = author }
            if case let .set(year) = mutation.publishedYear { $0.publishedYear = Int32(year) }
            if case let .set(pages) = mutation.pageCount { $0.pageCount = Int32(pages) }
            if let currentPage = mutation.currentPage { $0.currentPage = Int32(currentPage) }
            if let status = mutation.status { $0.status = toProtoReadingStatus(status) }
            if case let .set(key) = mutation.customCoverGCSKey { $0.customCoverGcsKey = key }
            if let skills = mutation.skills { $0.skills = skills }
            if case let .set(startedAt) = mutation.startedAt { $0.startedAt = Google_Protobuf_Timestamp(date: startedAt) }
            if case let .set(finishedAt) = mutation.finishedAt { $0.finishedAt = Google_Protobuf_Timestamp(date: finishedAt) }
            $0.updateMask = Google_Protobuf_FieldMask.with { mask in
                mask.paths = mutation.updateMaskPaths
            }
        }
    }

    public static func buildUpdateActionRequest(_ mutation: UpdateActionMutation) -> Reflectionread_V1_UpdateActionRequest {
        Reflectionread_V1_UpdateActionRequest.with {
            $0.id = mutation.id
            if let text = mutation.text { $0.text = text }
            if let isCompleted = mutation.isCompleted { $0.isCompleted = isCompleted }
            if case let .set(completedAt) = mutation.completedAt { $0.completedAt = Google_Protobuf_Timestamp(date: completedAt) }
            if let isUserEdited = mutation.isUserEdited { $0.isUserEdited = isUserEdited }
            if let sortOrder = mutation.sortOrder { $0.sortOrder = Int32(sortOrder) }
            $0.updateMask = Google_Protobuf_FieldMask.with { mask in
                mask.paths = mutation.updateMaskPaths
            }
        }
    }

    public static func buildUpdateMeRequest(_ mutation: UpdateMeMutation) -> Reflectionread_V1_UpdateMeRequest {
        Reflectionread_V1_UpdateMeRequest.with {
            if let displayName = mutation.displayName { $0.displayName = displayName }
            if case let .set(headline) = mutation.roleHeadline { $0.roleHeadline = headline }
            if case let .set(bio) = mutation.bio { $0.bio = bio }
            if case let .set(avatarKey) = mutation.avatarGCSKey { $0.avatarGcsKey = avatarKey }
            if let focusSkills = mutation.focusSkills { $0.focusSkills = focusSkills }
            $0.updateMask = Google_Protobuf_FieldMask.with { mask in
                mask.paths = mutation.updateMaskPaths
            }
        }
    }

    private static func mapReadingStatus(_ proto: Reflectionread_V1_ReadingStatus) -> ReadingStatusValue {
        switch proto {
        case .reading: .reading
        case .read: .read
        case .wantToRead: .wantToRead
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    private static func mapNoteKind(_ proto: Reflectionread_V1_NoteKind) -> NoteKindValue {
        switch proto {
        case .text: .text
        case .voice: .voice
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    private static func mapTranscriptionStatus(_ proto: Reflectionread_V1_TranscriptionStatus) -> TranscriptionStatusValue {
        switch proto {
        case .pendingUpload: .pendingUpload
        case .processing: .processing
        case .ready: .ready
        case .failed: .failed
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    private static func mapReflectionStatus(_ proto: Reflectionread_V1_ReflectionStatus) -> ReflectionStatusValue {
        switch proto {
        case .queued: .queued
        case .processing: .processing
        case .ready: .ready
        case .failed: .failed
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    public static func mapInsightsPeriod(_ proto: Reflectionread_V1_InsightsPeriod) -> InsightsPeriodValue {
        switch proto {
        case .threeMonths: .threeMonths
        case .year: .year
        case .all: .all
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }

    private static func mapInsightSnapshotStatus(_ proto: Reflectionread_V1_InsightSnapshotStatus) -> InsightSnapshotStatusValue {
        switch proto {
        case .queued: .queued
        case .processing: .processing
        case .ready: .ready
        case .insufficientData: .insufficientData
        case .failed: .failed
        case .unspecified, .UNRECOGNIZED: .unspecified
        }
    }
}
