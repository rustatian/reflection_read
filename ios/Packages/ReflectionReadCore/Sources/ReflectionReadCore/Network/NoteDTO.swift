import Foundation

public struct NoteDTO: Sendable, Equatable, Identifiable {
    public let id: String
    public let userBookID: String
    public let kind: NoteKindValue
    public let content: String
    public let waveformPeaks: [Float]
    public let audioDurationSec: Int?
    public let audioSizeBytes: Int?
    public let transcriptionStatus: TranscriptionStatusValue
    public let transcriptionError: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        id: String,
        userBookID: String,
        kind: NoteKindValue,
        content: String = "",
        waveformPeaks: [Float] = [],
        audioDurationSec: Int? = nil,
        audioSizeBytes: Int? = nil,
        transcriptionStatus: TranscriptionStatusValue = .unspecified,
        transcriptionError: String? = nil,
        createdAt: Date = .distantPast,
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.kind = kind
        self.content = content
        self.waveformPeaks = waveformPeaks
        self.audioDurationSec = audioDurationSec
        self.audioSizeBytes = audioSizeBytes
        self.transcriptionStatus = transcriptionStatus
        self.transcriptionError = transcriptionError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}
