import Foundation
import SwiftData

/// Frozen pre-E2EE SwiftData schema (1.0.0) preserved for lightweight migration of existing installs.
public enum ReflectionReadSchemaV1: VersionedSchema {
    public static let versionIdentifier = Schema.Version(1, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            LocalReflection.self,
            LocalReflectionAction.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
    }

    @Model
    public final class LocalBook {
        #Unique<LocalBook>([\.id])
        #Index<LocalBook>([\.statusRaw, \.updatedAt], [\.deletedAt])

        public var id: String
        public var catalogBookID: String?
        public var title: String
        public var author: String
        public var publishedYear: Int?
        public var pageCount: Int?
        public var currentPage: Int
        public var progressPercent: Int
        public var statusRaw: String
        public var coverURLString: String?
        public var customCoverLocalPath: String?
        public var skillNames: [String]
        public var notesCount: Int
        public var startedAt: Date?
        public var finishedAt: Date?
        public var createdAt: Date
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            catalogBookID: String? = nil,
            title: String,
            author: String,
            publishedYear: Int? = nil,
            pageCount: Int? = nil,
            currentPage: Int = 0,
            progressPercent: Int = 0,
            statusRaw: String = ReadingStatusValue.reading.rawValue,
            coverURLString: String? = nil,
            customCoverLocalPath: String? = nil,
            skillNames: [String] = [],
            notesCount: Int = 0,
            startedAt: Date? = nil,
            finishedAt: Date? = nil,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.catalogBookID = catalogBookID
            self.title = title
            self.author = author
            self.publishedYear = publishedYear
            self.pageCount = pageCount
            self.currentPage = currentPage
            self.progressPercent = progressPercent
            self.statusRaw = statusRaw
            self.coverURLString = coverURLString
            self.customCoverLocalPath = customCoverLocalPath
            self.skillNames = skillNames
            self.notesCount = notesCount
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalSkill {
        #Unique<LocalSkill>([\.id])
        #Index<LocalSkill>([\.deletedAt, \.name])

        public var id: String
        public var name: String
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            name: String,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.name = name
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalNote {
        #Unique<LocalNote>([\.id])
        #Index<LocalNote>([\.userBookID, \.createdAt], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var kindRaw: String
        public var content: String
        public var waveformPeaks: [Float]
        public var audioDurationSec: Int?
        public var audioSizeBytes: Int?
        public var localAudioPath: String?
        public var transcriptionStatusRaw: String
        public var transcriptionError: String?
        public var createdAt: Date
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            userBookID: String,
            kindRaw: String = NoteKindValue.text.rawValue,
            content: String = "",
            waveformPeaks: [Float] = [],
            audioDurationSec: Int? = nil,
            audioSizeBytes: Int? = nil,
            localAudioPath: String? = nil,
            transcriptionStatusRaw: String = TranscriptionStatusValue.unspecified.rawValue,
            transcriptionError: String? = nil,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.kindRaw = kindRaw
            self.content = content
            self.waveformPeaks = waveformPeaks
            self.audioDurationSec = audioDurationSec
            self.audioSizeBytes = audioSizeBytes
            self.localAudioPath = localAudioPath
            self.transcriptionStatusRaw = transcriptionStatusRaw
            self.transcriptionError = transcriptionError
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalReflection {
        #Unique<LocalReflection>([\.id])
        #Index<LocalReflection>([\.userBookID, \.version], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var version: Int
        public var statusRaw: String
        public var whatStayed: String?
        public var whereStuck: String?
        public var ahaMoments: String?
        public var personalConnections: String?
        public var summaryShort: String?
        public var sourceNotesWatermark: Int64
        public var generatedAt: Date?
        public var stale: Bool
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            userBookID: String,
            version: Int = 1,
            statusRaw: String = ReflectionStatusValue.queued.rawValue,
            whatStayed: String? = nil,
            whereStuck: String? = nil,
            ahaMoments: String? = nil,
            personalConnections: String? = nil,
            summaryShort: String? = nil,
            sourceNotesWatermark: Int64 = 0,
            generatedAt: Date? = nil,
            stale: Bool = false,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.version = version
            self.statusRaw = statusRaw
            self.whatStayed = whatStayed
            self.whereStuck = whereStuck
            self.ahaMoments = ahaMoments
            self.personalConnections = personalConnections
            self.summaryShort = summaryShort
            self.sourceNotesWatermark = sourceNotesWatermark
            self.generatedAt = generatedAt
            self.stale = stale
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalReflectionAction {
        #Unique<LocalReflectionAction>([\.id])
        #Index<LocalReflectionAction>([\.userBookID, \.sortOrder], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var reflectionID: String?
        public var text: String
        public var isCompleted: Bool
        public var completedAt: Date?
        public var isUserEdited: Bool
        public var sortOrder: Int
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            userBookID: String,
            reflectionID: String? = nil,
            text: String,
            isCompleted: Bool = false,
            completedAt: Date? = nil,
            isUserEdited: Bool = false,
            sortOrder: Int = 0,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.reflectionID = reflectionID
            self.text = text
            self.isCompleted = isCompleted
            self.completedAt = completedAt
            self.isUserEdited = isUserEdited
            self.sortOrder = sortOrder
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalInsightSnapshot {
        #Unique<LocalInsightSnapshot>([\.id])
        #Index<LocalInsightSnapshot>([\.periodRaw, \.updatedAt], [\.deletedAt])

        public var id: String
        public var periodRaw: String
        public var statusRaw: String
        public var keyInsight: String?
        public var generatedAt: Date?
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64

        public init(
            id: String,
            periodRaw: String = InsightsPeriodValue.unspecified.rawValue,
            statusRaw: String = InsightSnapshotStatusValue.ready.rawValue,
            keyInsight: String? = nil,
            generatedAt: Date? = nil,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0
        ) {
            self.id = id
            self.periodRaw = periodRaw
            self.statusRaw = statusRaw
            self.keyInsight = keyInsight
            self.generatedAt = generatedAt
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
        }
    }

    @Model
    public final class LocalReaderProfile {
        #Unique<LocalReaderProfile>([\.id])

        public var id: String
        public var displayName: String
        public var roleHeadline: String?
        public var bio: String?
        public var avatarURLString: String?
        public var focusSkillNames: [String]
        public var aiConsentAt: Date?
        public var voiceMinutesUsed: Double
        public var voiceMinutesLimit: Int
        public var reflectionsUsed: Int
        public var reflectionsLimit: Int
        public var periodResetsAt: Date
        public var updatedAt: Date

        public init(
            id: String,
            displayName: String,
            roleHeadline: String? = nil,
            bio: String? = nil,
            avatarURLString: String? = nil,
            focusSkillNames: [String] = [],
            aiConsentAt: Date? = nil,
            voiceMinutesUsed: Double = 0,
            voiceMinutesLimit: Int = 10,
            reflectionsUsed: Int = 0,
            reflectionsLimit: Int = 2,
            periodResetsAt: Date = .distantFuture,
            updatedAt: Date = .distantPast
        ) {
            self.id = id
            self.displayName = displayName
            self.roleHeadline = roleHeadline
            self.bio = bio
            self.avatarURLString = avatarURLString
            self.focusSkillNames = focusSkillNames
            self.aiConsentAt = aiConsentAt
            self.voiceMinutesUsed = voiceMinutesUsed
            self.voiceMinutesLimit = voiceMinutesLimit
            self.reflectionsUsed = reflectionsUsed
            self.reflectionsLimit = reflectionsLimit
            self.periodResetsAt = periodResetsAt
            self.updatedAt = updatedAt
        }
    }
}
