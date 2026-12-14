import Foundation
import ReflectionReadCore

struct AppStubMediaClient: MediaTransferClientProtocol {
    let downloadHandler: (@Sendable (URL, URL) async throws(APIError) -> Void)?

    init(downloadHandler: (@Sendable (URL, URL) async throws(APIError) -> Void)? = nil) {
        self.downloadHandler = downloadHandler
    }

    init(encryptedFilesByURL: [URL: URL]) {
        self.downloadHandler = { remoteURL, destinationURL throws(APIError) in
            guard let sourceURL = encryptedFilesByURL[remoteURL] else {
                throw .notFound("Missing encrypted stub blob")
            }
            do {
                let data = try Data(contentsOf: sourceURL)
                try data.write(to: destinationURL, options: .atomic)
            } catch {
                throw .mediaTransferFailed(500)
            }
        }
    }

    func uploadFile(from localFileURL: URL, to upload: SignedUploadInfo) async throws(APIError) {}

    func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        if let downloadHandler {
            try await downloadHandler(remoteURL, destinationURL)
        }
    }
}
