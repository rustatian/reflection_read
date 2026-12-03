import Foundation

public struct SignedUploadInfo: Codable, Sendable, Equatable {
    public let objectKey: String
    public let uploadURL: URL
    public let uploadHeaders: [String: String]
    public let expiresAt: Date
    public let maxBytes: Int64

    public init(
        objectKey: String,
        uploadURL: URL,
        uploadHeaders: [String: String],
        expiresAt: Date,
        maxBytes: Int64
    ) {
        self.objectKey = objectKey
        self.uploadURL = uploadURL
        self.uploadHeaders = uploadHeaders
        self.expiresAt = expiresAt
        self.maxBytes = maxBytes
    }
}
