import Foundation

public struct VoiceNoteUploadMutation: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let localAudioPath: String
    public let audioDurationSec: Int
    public let audioSizeBytes: Int
    public let waveformPeaks: [Float]
    public let createdAt: Date
    public var signedUpload: SignedUploadInfo?
    public var audioUploaded: Bool
    public var signedURLRefreshCount: Int
    public let transcribeIdempotencyKey: String
    public var localTranscript: String?

    public init(
        id: String,
        userBookID: String,
        localAudioPath: String,
        audioDurationSec: Int,
        audioSizeBytes: Int,
        waveformPeaks: [Float],
        createdAt: Date,
        signedUpload: SignedUploadInfo? = nil,
        audioUploaded: Bool = false,
        signedURLRefreshCount: Int = 0,
        transcribeIdempotencyKey: String,
        localTranscript: String? = nil
    ) {
        self.id = id
        self.userBookID = userBookID
        self.localAudioPath = localAudioPath
        self.audioDurationSec = audioDurationSec
        self.audioSizeBytes = audioSizeBytes
        self.waveformPeaks = waveformPeaks
        self.createdAt = createdAt
        self.signedUpload = signedUpload
        self.audioUploaded = audioUploaded
        self.signedURLRefreshCount = signedURLRefreshCount
        self.transcribeIdempotencyKey = transcribeIdempotencyKey
        self.localTranscript = localTranscript
    }
}
