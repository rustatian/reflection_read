import Foundation
import ReflectionReadCore
import Synchronization
import Testing

struct URLSessionMediaClientTests {
    final class StubURLProtocol: URLProtocol {
        static let handlers = Mutex<[String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)]>([:])

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = request.url?.absoluteString ?? ""
            guard let block = Self.handlers.withLock({ $0[key] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try block(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    @Test
    func uploadsFileWithSignedHeadersAndRejectsNon2xxStatus() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appending(path: "media-upload-\(UUID().uuidString).m4a")
        try Data("audio-bytes".utf8).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = URLSessionMediaClient(session: URLSession(configuration: config))

        let successURL = URL(string: "https://storage.googleapis.com/bucket/upload-ok-\(UUID().uuidString).m4a")!
        let deniedURL = URL(string: "https://storage.googleapis.com/bucket/upload-403-\(UUID().uuidString).m4a")!
        let capturedHeaders = Mutex<[String: String]>([:])

        StubURLProtocol.handlers.withLock { map in
            map[successURL.absoluteString] = { request in
                capturedHeaders.withLock { $0 = request.allHTTPHeaderFields ?? [:] }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            map[deniedURL.absoluteString] = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer {
            StubURLProtocol.handlers.withLock { map in
                map.removeValue(forKey: successURL.absoluteString)
                map.removeValue(forKey: deniedURL.absoluteString)
            }
        }

        let headers = [
            "Content-Type": "audio/mp4",
            "x-goog-content-length-range": "1,2097152",
        ]
        try await client.uploadFile(
            from: tempURL,
            to: SignedUploadInfo(
                objectKey: "k1", uploadURL: successURL, uploadHeaders: headers,
                expiresAt: Date().addingTimeInterval(300), maxBytes: 2_097_152)
        )
        let seen = capturedHeaders.withLock { $0 }
        #expect(seen["Content-Type"] == "audio/mp4")
        #expect(seen["x-goog-content-length-range"] == "1,2097152")

        let error = await #expect(throws: APIError.self) {
            try await client.uploadFile(
                from: tempURL,
                to: SignedUploadInfo(
                    objectKey: "k2", uploadURL: deniedURL, uploadHeaders: headers,
                    expiresAt: Date().addingTimeInterval(300), maxBytes: 2_097_152)
            )
        }
        #expect(error == .mediaTransferFailed(403))
    }

    @Test
    func downloadsFileToDestinationAndRejectsNon2xxStatus() async throws {
        let destURL = FileManager.default.temporaryDirectory.appending(path: "media-download-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = URLSessionMediaClient(session: URLSession(configuration: config))

        let okURL = URL(string: "https://storage.googleapis.com/bucket/download-ok-\(UUID().uuidString).m4a")!
        let missingURL = URL(string: "https://storage.googleapis.com/bucket/download-404-\(UUID().uuidString).m4a")!
        let expectedBytes = Data([0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41])

        StubURLProtocol.handlers.withLock { map in
            map[okURL.absoluteString] = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, expectedBytes)
            }
            map[missingURL.absoluteString] = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer {
            StubURLProtocol.handlers.withLock { map in
                map.removeValue(forKey: okURL.absoluteString)
                map.removeValue(forKey: missingURL.absoluteString)
            }
        }

        try await client.downloadFile(from: okURL, to: destURL)
        #expect(try Data(contentsOf: destURL) == expectedBytes)

        let error = await #expect(throws: APIError.self) {
            try await client.downloadFile(from: missingURL, to: destURL)
        }
        #expect(error == .mediaTransferFailed(404))
    }

    @Test
    func mapsURLErrorCancelledToAPIErrorCancelled() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appending(path: "media-cancel-\(UUID().uuidString).enc")
        let destURL = FileManager.default.temporaryDirectory.appending(
            path: "media-cancel-dst-\(UUID().uuidString).enc")
        try Data("encrypted-bytes".utf8).write(to: tempURL)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: destURL)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = URLSessionMediaClient(session: URLSession(configuration: config))

        let cancelURL = URL(string: "https://storage.googleapis.com/bucket/cancel-\(UUID().uuidString).enc")!
        StubURLProtocol.handlers.withLock { map in
            map[cancelURL.absoluteString] = { _ in
                throw URLError(.cancelled)
            }
        }
        defer {
            StubURLProtocol.handlers.withLock { map in
                _ = map.removeValue(forKey: cancelURL.absoluteString)
            }
        }

        let uploadErr = await #expect(throws: APIError.self) {
            try await client.uploadFile(
                from: tempURL,
                to: SignedUploadInfo(
                    objectKey: "k-cancel",
                    uploadURL: cancelURL,
                    uploadHeaders: [:],
                    expiresAt: Date().addingTimeInterval(300),
                    maxBytes: 1024
                )
            )
        }
        #expect(uploadErr == .cancelled)

        let downloadErr = await #expect(throws: APIError.self) {
            try await client.downloadFile(from: cancelURL, to: destURL)
        }
        #expect(downloadErr == .cancelled)
    }
}
