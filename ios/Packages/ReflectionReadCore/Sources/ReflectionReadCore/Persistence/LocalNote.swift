import Foundation
import SwiftData

@Model
public final class LocalNote {
    /// Sentinel `userBookID` for orphan remote note tombstones kept so deleted note IDs continue
    /// filtering reflection themes without appearing in book queries or GDPR exports.
    public static let tombstonePlaceholderBookID = ""

    #Unique<LocalNote>([\.id])
    #Index<LocalNote>([\.userBookID, \.createdAt], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var kindRaw: String
    public var content: String
    public var aiSummary: String? = nil
    public var waveformPeaks: [Float]
    public var audioDurationSec: Int?
    public var audioSizeBytes: Int?
    public var localAudioPath: String?
    public var audioBlobID: String? = nil
    public var transcriptionStatusRaw: String
    public var transcriptionError: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var contentUpdatedAt: Date? = nil
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        kind: NoteKindValue,
        content: String = "",
        aiSummary: String? = nil,
        waveformPeaks: [Float] = [],
        audioDurationSec: Int? = nil,
        audioSizeBytes: Int? = nil,
        localAudioPath: String? = nil,
        audioBlobID: String? = nil,
        transcriptionStatus: TranscriptionStatusValue = .unspecified,
        transcriptionError: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        contentUpdatedAt: Date? = nil,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.kindRaw = kind.rawValue
        self.content = content
        self.aiSummary = aiSummary
        self.waveformPeaks = waveformPeaks
        self.audioDurationSec = audioDurationSec
        self.audioSizeBytes = audioSizeBytes
        self.localAudioPath = localAudioPath
        self.audioBlobID = audioBlobID
        self.transcriptionStatusRaw = transcriptionStatus.rawValue
        self.transcriptionError = transcriptionError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.contentUpdatedAt = contentUpdatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var effectiveContentUpdatedAt: Date {
        contentUpdatedAt ?? updatedAt
    }

    public var kind: NoteKindValue {
        get { NoteKindValue(rawValue: kindRaw) ?? .unspecified }
        set { kindRaw = newValue.rawValue }
    }

    public var transcriptionStatus: TranscriptionStatusValue {
        get { TranscriptionStatusValue(rawValue: transcriptionStatusRaw) ?? .unspecified }
        set { transcriptionStatusRaw = newValue.rawValue }
    }
}
