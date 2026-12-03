import Foundation
import ReflectionReadCore

actor FakeMediaTransferClient: MediaTransferClientProtocol {
    var uploadHandler: @Sendable (URL, SignedUploadInfo) async throws(APIError) -> Void
    var downloadHandler: @Sendable (URL, URL) async throws(APIError) -> Void
    private(set) var uploadedObjectKeys: [String] = []

    init(
        uploadHandler: @escaping @Sendable (URL, SignedUploadInfo) async throws(APIError) -> Void = { _, _ in },
        downloadHandler: @escaping @Sendable (URL, URL) async throws(APIError) -> Void = { _, _ in }
    ) {
        self.uploadHandler = uploadHandler
        self.downloadHandler = downloadHandler
    }

    func setUploadHandler(_ handler: @escaping @Sendable (URL, SignedUploadInfo) async throws(APIError) -> Void) {
        self.uploadHandler = handler
    }

    func uploadFile(from localURL: URL, to upload: SignedUploadInfo) async throws(APIError) {
        uploadedObjectKeys.append(upload.objectKey)
        try await uploadHandler(localURL, upload)
    }

    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        try await downloadHandler(remoteURL, destinationURL)
    }
}
