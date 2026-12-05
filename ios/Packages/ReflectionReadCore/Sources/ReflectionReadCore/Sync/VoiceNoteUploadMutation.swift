import Foundation

public struct VoiceNoteUploadMutation: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let localAudioPath: String
    public let audioDurationSec: Int
    public let audioSizeBytes: Int
    public let waveformPeaks: [Float]
    public let createdAt: Date
    public var localTranscript: String?

    public init(
        id: String,
        userBookID: String,
        localAudioPath: String,
        audioDurationSec: Int,
        audioSizeBytes: Int,
        waveformPeaks: [Float],
        createdAt: Date,
        localTranscript: String? = nil
    ) {
        self.id = id
        self.userBookID = userBookID
        self.localAudioPath = localAudioPath
        self.audioDurationSec = audioDurationSec
        self.audioSizeBytes = audioSizeBytes
        self.waveformPeaks = waveformPeaks
        self.createdAt = createdAt
        self.localTranscript = localTranscript
    }
}
