import Foundation

public struct SignedAudioURL: Sendable, Equatable {
    public let audioURL: URL
    public let expiresAt: Date

    public init(audioURL: URL, expiresAt: Date) {
        self.audioURL = audioURL
        self.expiresAt = expiresAt
    }
}
