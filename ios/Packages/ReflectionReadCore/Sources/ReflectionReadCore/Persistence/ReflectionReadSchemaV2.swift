import Foundation
import SwiftData

/// Frozen E2EE sync SwiftData schema (2.0.0) preserved for lightweight migration to V3.
public enum ReflectionReadSchemaV2: VersionedSchema {
    public static let versionIdentifier = Schema.Version(2, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            ReflectionReadSchemaV6.LocalReflection.self,
            ReflectionReadSchemaV6.LocalReflectionAction.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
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
        public var audioBlobID: String? = nil
        public var transcriptionStatusRaw: String
        public var transcriptionError: String?
        public var createdAt: Date
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64
        public var recordVersion: Int64 = 0

        public init(
            id: String,
            userBookID: String,
            kindRaw: String = NoteKindValue.text.rawValue,
            content: String = "",
            waveformPeaks: [Float] = [],
            audioDurationSec: Int? = nil,
            audioSizeBytes: Int? = nil,
            localAudioPath: String? = nil,
            audioBlobID: String? = nil,
            transcriptionStatusRaw: String = TranscriptionStatusValue.unspecified.rawValue,
            transcriptionError: String? = nil,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0,
            recordVersion: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.kindRaw = kindRaw
            self.content = content
            self.waveformPeaks = waveformPeaks
            self.audioDurationSec = audioDurationSec
            self.audioSizeBytes = audioSizeBytes
            self.localAudioPath = localAudioPath
            self.audioBlobID = audioBlobID
            self.transcriptionStatusRaw = transcriptionStatusRaw
            self.transcriptionError = transcriptionError
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
            self.recordVersion = recordVersion
        }
    }
}
