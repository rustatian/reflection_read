import Foundation

public protocol MediaTransferClientProtocol: Sendable {
    func uploadFile(from localURL: URL, to upload: SignedUploadInfo) async throws(APIError)
    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError)
}
