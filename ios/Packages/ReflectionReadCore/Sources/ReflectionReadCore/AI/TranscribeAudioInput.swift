import Foundation

public struct TranscribeAudioInput: Sendable, Equatable {
    public let audioData: Data
    public let contentType: String
    public let durationSeconds: Int32
    public let bookTitle: String
    public let bookAuthor: String

    public init(
        audioData: Data,
        contentType: String = "audio/mp4",
        durationSeconds: Int32,
        bookTitle: String = "",
        bookAuthor: String = ""
    ) {
        self.audioData = audioData
        self.contentType = contentType
        self.durationSeconds = durationSeconds
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
    }
}
