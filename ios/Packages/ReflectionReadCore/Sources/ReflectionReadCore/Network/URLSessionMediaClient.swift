import Foundation

public struct URLSessionMediaClient: MediaTransferClientProtocol {
    private let session: URLSession
    private let transferTimeout: TimeInterval

    public init(session: URLSession = .shared, transferTimeout: TimeInterval = 60) {
        self.session = session
        self.transferTimeout = transferTimeout
    }

    public func uploadFile(from localURL: URL, to upload: SignedUploadInfo) async throws(APIError) {
        var request = URLRequest(url: upload.uploadURL, timeoutInterval: transferTimeout)
        request.httpMethod = "PUT"
        for (header, value) in upload.uploadHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }

        do {
            let (_, response) = try await session.upload(for: request, fromFile: localURL)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw APIError.unavailable("Received an invalid upload response.")
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw APIError.mediaTransferFailed(httpResponse.statusCode)
            }
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw .cancelled
        } catch {
            throw .unavailable("Media upload failed. Check your connection and try again.")
        }
    }

    public func downloadFile(from remoteURL: URL, to destinationURL: URL) async throws(APIError) {
        let request = URLRequest(url: remoteURL, timeoutInterval: transferTimeout)
        do {
            let (temporaryURL, response) = try await session.download(for: request)
            let fileManager = FileManager.default
            defer { try? fileManager.removeItem(at: temporaryURL) }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw APIError.unavailable("Received an invalid download response.")
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw APIError.mediaTransferFailed(httpResponse.statusCode)
            }

            let directory = destinationURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
            #if os(iOS)
                try? fileManager.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: destinationURL.path
                )
            #endif
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw .cancelled
        } catch {
            throw .unavailable("Media download failed. Check your connection and try again.")
        }
    }
}
