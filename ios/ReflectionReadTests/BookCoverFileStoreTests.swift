import Foundation
import ImageIO
import Synchronization
import Testing
import UIKit
@testable import ReflectionRead

struct BookCoverFileStoreTests {
    private final class StubCoverURLProtocol: URLProtocol, @unchecked Sendable {
        typealias Handler = @Sendable (URLRequest) async -> (Int, Data)?

        static let handlers = Mutex<[String: Handler]>([:])

        private let cancelled = Mutex(false)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = request.url?.absoluteString ?? ""
            guard let handler = Self.handlers.withLock({ $0[key] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }

            let capturedRequest = request
            Task {
                guard let (statusCode, data) = await handler(capturedRequest) else {
                    if !self.cancelled.withLock({ $0 }) {
                        self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    }
                    return
                }
                guard !self.cancelled.withLock({ $0 }), let url = capturedRequest.url,
                    let response = HTTPURLResponse(
                        url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)
                else {
                    return
                }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {
            cancelled.withLock { $0 = true }
        }
    }

    @Test
    func sourceKeyAndMaxPixelSizeIsolateMemoryCacheEntries() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookCoverFileStore(baseDirectory: tempDir)
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 600, height: 900, color: .systemRed)
        let fileURL = try store.saveCustomCover(bookID: "book-isolation", jpegData: jpegData)

        let small = try #require(
            await store.loadOrFetchCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        let smallPixels = pixelDimensions(of: small)
        #expect(max(smallPixels.width, smallPixels.height) <= 162)

        // Smaller cached thumbnail must never satisfy a larger pixel-size lookup.
        #expect(store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 474) == nil)
        #expect(store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162) != nil)

        let large = try #require(
            await store.loadOrFetchCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 474)
        )
        let largePixels = pixelDimensions(of: large)
        #expect(max(largePixels.width, largePixels.height) <= 474)
        #expect(max(largePixels.width, largePixels.height) > max(smallPixels.width, smallPixels.height))

        #expect(store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
        #expect(store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 474) != nil)
    }

    @Test
    func memoryCacheHitReturnsImageWithoutDiskReDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookCoverFileStore(baseDirectory: tempDir)
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 400, height: 600, color: .systemBlue)
        let fileURL = try store.saveCustomCover(bookID: "book-mem-hit", jpegData: jpegData)

        let initial = await store.loadOrFetchCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 210)
        #expect(initial != nil)

        // Delete the file from disk so any disk decode would fail.
        try FileManager.default.removeItem(at: fileURL)

        let syncCached = store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 210)
        #expect(syncCached != nil)

        let asyncCached = await store.loadOrFetchCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 210)
        #expect(asyncCached != nil)

        // An uncached pixel size has neither memory hit nor disk file.
        #expect(store.cachedCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 342) == nil)
        #expect(await store.loadOrFetchCoverImage(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 342) == nil)
    }

    @Test
    func invalidateCacheAndSaveOverwritesEvictAllPixelVariants() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookCoverFileStore(baseDirectory: tempDir)
        let redJPEG = try TestImageHelpers.makeSolidJPEGData(width: 500, height: 750, color: .red)
        let blueJPEG = try TestImageHelpers.makeSolidJPEGData(width: 500, height: 750, color: .blue)

        let coverURL = try store.saveCustomCover(bookID: "book-overwrite", jpegData: redJPEG)
        _ = try #require(await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162))
        _ = try #require(await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 420))

        store.invalidateCache(forLocalPath: coverURL.path)
        #expect(store.cachedCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(store.cachedCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 420) == nil)

        // Re-populate cache, then overwrite via saveCustomCover.
        let beforeOverwrite = try #require(
            await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: beforeOverwrite) == .red)

        _ = try store.saveCustomCover(bookID: "book-overwrite", jpegData: blueJPEG)
        #expect(store.cachedCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        let afterOverwrite = try #require(
            await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(TestImageHelpers.dominantChannel(of: afterOverwrite) == .blue)

        // Overwrite via saveAvatar must also evict cached avatar variants.
        let avatarURL = try store.saveAvatar(userID: "user-1", jpegData: redJPEG)
        _ = try #require(
            await store.loadOrFetchCoverImage(localPath: avatarURL.path, remoteURL: nil, maxPixelSize: 180))
        _ = try store.saveAvatar(userID: "user-1", jpegData: blueJPEG)
        #expect(store.cachedCoverImage(localPath: avatarURL.path, remoteURL: nil, maxPixelSize: 180) == nil)
        let updatedAvatar = try #require(
            await store.loadOrFetchCoverImage(localPath: avatarURL.path, remoteURL: nil, maxPixelSize: 180)
        )
        #expect(TestImageHelpers.dominantChannel(of: updatedAvatar) == .blue)
    }

    @Test
    func wipeAllStoredCoversClearsFilesAndMemoryCache() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .systemGreen)
        let remoteURL = URL(string: "https://storage.googleapis.com/covers/wipe-\(UUID().uuidString).jpg")!
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in (200, jpegData) }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let coverURL = try store.saveCustomCover(bookID: "book-wipe", jpegData: jpegData)
        let avatarURL = try store.saveAvatar(userID: "user-wipe", jpegData: jpegData)

        #expect(await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
        #expect(await store.loadOrFetchCoverImage(localPath: avatarURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
        #expect(await store.loadOrFetchCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) != nil)

        await store.wipeAllStoredCovers()

        #expect(store.cachedCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(store.cachedCoverImage(localPath: avatarURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(store.cachedCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        #expect(FileManager.default.fileExists(atPath: coverURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: avatarURL.path) == false)
    }

    @Test(arguments: [120, 162, 210, 420, 474])
    func downsampledPixelBoundsRespectMaxPixelSize(maxPixelSize: Int) async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookCoverFileStore(baseDirectory: tempDir)
        let largeJPEG = try TestImageHelpers.makeSolidJPEGData(width: 1200, height: 1800, color: .systemTeal)
        let coverURL = try store.saveCustomCover(bookID: "book-bounds-\(maxPixelSize)", jpegData: largeJPEG)

        let diskThumb = try #require(
            await store.loadOrFetchCoverImage(localPath: coverURL.path, remoteURL: nil, maxPixelSize: maxPixelSize)
        )
        let diskPixels = pixelDimensions(of: diskThumb)
        #expect(max(diskPixels.width, diskPixels.height) == maxPixelSize)

        let inlineThumb = try #require(
            BookCoverFileStore.decodeThumbnail(from: largeJPEG, maxPixelSize: maxPixelSize)
        )
        let inlinePixels = pixelDimensions(of: inlineThumb)
        #expect(max(inlinePixels.width, inlinePixels.height) == maxPixelSize)
    }

    @Test
    func remoteURLDeduplicatesConcurrentDownloadsAndKeepsActiveWaiterWhenOneCancels() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 600, height: 900, color: .systemOrange)
        let baseString = "https://storage.googleapis.com/covers/dedup-\(UUID().uuidString).jpg"
        let urlSig1 = URL(string: "\(baseString)?sig=1")!
        let urlSig2 = URL(string: "\(baseString)?sig=2")!
        let gate = TestAsyncGate()
        let startedGate = TestAsyncGate()
        let requestCount = Mutex(0)

        StubCoverURLProtocol.handlers.withLock {
            $0[urlSig1.absoluteString] = { _ in
                requestCount.withLock { $0 += 1 }
                await startedGate.open()
                await gate.wait()
                return (200, jpegData)
            }
            $0[urlSig2.absoluteString] = { _ in
                requestCount.withLock { $0 += 1 }
                return (200, jpegData)
            }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { map in
                map.removeValue(forKey: urlSig1.absoluteString)
                map.removeValue(forKey: urlSig2.absoluteString)
            }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())

        let activeTask = Task {
            await store.loadOrFetchCoverImage(localPath: nil, remoteURL: urlSig1, maxPixelSize: 474)
        }
        await startedGate.wait()

        let cancelledStarted = TestAsyncGate()
        let cancelledTask = Task {
            await cancelledStarted.open()
            return await store.loadOrFetchCoverImage(localPath: nil, remoteURL: urlSig1, maxPixelSize: 162)
        }
        await cancelledStarted.wait()
        await Task.yield()
        cancelledTask.cancel()

        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == nil)

        await gate.open()
        let activeImage = try #require(await activeTask.value)
        let activePixels = pixelDimensions(of: activeImage)
        #expect(max(activePixels.width, activePixels.height) == 474)
        #expect(requestCount.withLock { $0 } == 1)

        // Renewed signed query URL reuses the cached disk file with zero extra HTTP requests.
        let rotatedResult = try #require(
            await store.loadOrFetchCoverImage(localPath: nil, remoteURL: urlSig2, maxPixelSize: 210)
        )
        #expect(max(pixelDimensions(of: rotatedResult).width, pixelDimensions(of: rotatedResult).height) == 210)
        #expect(requestCount.withLock { $0 } == 1)
    }

    @Test
    func localReadingUsesDiskAndDefersMissingCatalogCoversUntilValidation() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = try #require(URL(string: "https://example.com/\(UUID().uuidString).jpg"))
        let jpeg = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .blue)
        let requests = Mutex(0)
        StubCoverURLProtocol.handlers.withLock {
            $0[url.absoluteString] = { _ in
                requests.withLock { $0 += 1 }
                return (200, jpeg)
            }
        }
        defer { StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: url.absoluteString) } }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        #expect(await store.loadOrFetchCoverImage(localPath: nil, remoteURL: url, allowDownload: false) == nil)
        #expect(requests.withLock { $0 } == 0)
        #expect(await store.loadOrFetchCoverImage(localPath: nil, remoteURL: url) != nil)
        #expect(requests.withLock { $0 } == 1)

        let reopened = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        #expect(await reopened.loadOrFetchCoverImage(localPath: nil, remoteURL: url, allowDownload: false) != nil)
        #expect(requests.withLock { $0 } == 1)
    }

    @Test
    func synchronousLookupDoesNotShortCircuitLocalPathWhenRemoteURLIsCached() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let redLocalJPEG = try TestImageHelpers.makeSolidJPEGData(width: 400, height: 600, color: .red)
        let blueRemoteJPEG = try TestImageHelpers.makeSolidJPEGData(width: 400, height: 600, color: .blue)
        let remoteURL = URL(string: "https://storage.googleapis.com/covers/c1-regression-\(UUID().uuidString).jpg")!
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in (200, blueRemoteJPEG) }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let remoteImage = try #require(
            await store.loadOrFetchCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 342)
        )
        #expect(TestImageHelpers.dominantChannel(of: remoteImage) == .blue)

        let localCoverURL = try store.saveCustomCover(bookID: "book-c1", jpegData: redLocalJPEG)
        #expect(
            BookCoverView.synchronousCachedCoverImage(
                localPath: localCoverURL.path,
                remoteURL: remoteURL,
                encryptedBlobID: nil,
                maxPixelSize: 342,
                store: store
            ) == nil
        )
        #expect(
            BookCoverView.synchronousCachedCoverImage(
                localPath: nil,
                remoteURL: remoteURL,
                encryptedBlobID: "blob-1",
                maxPixelSize: 342,
                store: store
            ) == nil
        )
        #expect(
            BookCoverView.synchronousCachedCoverImage(
                localPath: nil,
                remoteURL: remoteURL,
                encryptedBlobID: nil,
                maxPixelSize: 342,
                store: store
            ) != nil
        )

        let resolvedLocal = try #require(
            await store.loadOrFetchCoverImage(localPath: localCoverURL.path, remoteURL: remoteURL, maxPixelSize: 342)
        )
        #expect(TestImageHelpers.dominantChannel(of: resolvedLocal) == .red)

        let nonStandardizedPath =
            localCoverURL
            .deletingLastPathComponent()
            .appending(path: "../Covers/\(localCoverURL.lastPathComponent)")
            .path
        let cachedFromNormalizedPath = try #require(
            BookCoverView.synchronousCachedCoverImage(
                localPath: nonStandardizedPath,
                remoteURL: remoteURL,
                encryptedBlobID: nil,
                maxPixelSize: 342,
                store: store
            )
        )
        #expect(TestImageHelpers.dominantChannel(of: cachedFromNormalizedPath) == .red)
    }

    @Test
    @MainActor
    func missingLocalPathReturnsFalseAndFallsBackToRemoteURL() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .systemPurple)
        let remoteURL = URL(string: "https://storage.googleapis.com/covers/fallback-\(UUID().uuidString).jpg")!
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in (200, jpegData) }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let missingPath = tempDir.appending(path: "missing-cover.jpg").path

        #expect(await store.loadOrFetchCoverImage(localPath: missingPath, remoteURL: nil) == nil)

        let fallback = await store.loadOrFetchCoverImage(
            localPath: missingPath, remoteURL: remoteURL, maxPixelSize: 210)
        #expect(fallback != nil)
        #expect(store.cachedCoverImage(localPath: missingPath, remoteURL: remoteURL, maxPixelSize: 210) != nil)
    }

    @Test
    func normalizeCoverJPEGDownscalesOversizedImageAndRejectsCorruptData() throws {
        let oversized = try TestImageHelpers.makeSolidJPEGData(width: 2400, height: 1600, color: .systemIndigo)
        let normalized = try #require(BookCoverFileStore.normalizeCoverJPEG(from: oversized))
        let decoded = try #require(UIImage(data: normalized))
        let pixels = pixelDimensions(of: decoded)
        #expect(max(pixels.width, pixels.height) == 800)
        #expect(BookCoverFileStore.normalizeCoverJPEG(from: Data("not-an-image".utf8)) == nil)
    }

    @Test(arguments: [404, 500, 200])
    func remoteCoverDownloadRejectsHTTPErrorsAndCorruptPayloadsWithoutCaching(statusCode: Int) async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = statusCode == 200 ? Data("corrupt-image-bytes".utf8) : Data()
        let remoteURL = URL(string: "https://storage.googleapis.com/covers/bad-\(statusCode)-\(UUID().uuidString).jpg")!
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in (statusCode, payload) }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let image = await store.loadOrFetchCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 210)
        #expect(image == nil)
        #expect(store.cachedCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 210) == nil)
    }

    @Test
    func wipeAllStoredCoversCancelsInFlightRemoteDownload() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .systemGreen)
        let remoteURL = URL(string: "https://storage.googleapis.com/covers/wipe-inflight-\(UUID().uuidString).jpg")!
        let startedGate = TestAsyncGate()
        let releaseGate = TestAsyncGate()
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in
                await startedGate.open()
                await releaseGate.wait()
                return (200, jpegData)
            }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }

        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let downloadTask = Task {
            await store.loadOrFetchCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 210)
        }
        await startedGate.wait()

        let wipeTask = Task {
            await store.wipeAllStoredCovers()
        }
        await releaseGate.open()
        await wipeTask.value
        let result = await downloadTask.value

        #expect(result == nil)
        #expect(store.cachedCoverImage(localPath: nil, remoteURL: remoteURL, maxPixelSize: 210) == nil)
        #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
    }

    @Test
    func coverImageMemoryCacheRejectsStaleInsertAfterSourceInvalidationWipeAndRollover() throws {
        let image = try #require(UIImage(systemName: "book"))
        let asset = LoadedCoverAsset(image: image, fileStamp: "s1")
        let cache = CoverImageMemoryCache()

        // Invalidating another source must not reject an in-flight insert for src-keep.
        let kept = cache.lookup(forSourceKey: "src-keep", maxPixelSize: 162)
        cache.removeImages(forSourceKey: "src-other")
        #expect(
            cache.insert(asset, forSourceKey: "src-keep", maxPixelSize: 162, expectedGeneration: kept.generation)
        )

        // Invalidating the same source rejects a stale insert carrying the old token.
        let beforeRemove = cache.lookup(forSourceKey: "src-keep", maxPixelSize: 162)
        cache.removeImages(forSourceKey: "src-keep")
        #expect(
            cache.insert(
                asset,
                forSourceKey: "src-keep",
                maxPixelSize: 162,
                expectedGeneration: beforeRemove.generation
            ) == false
        )
        #expect(cache.asset(forSourceKey: "src-keep", maxPixelSize: 162) == nil)

        // removeAll invalidates every source token.
        let beforeWipe = cache.lookup(forSourceKey: "src-wipe", maxPixelSize: 162)
        cache.removeAll()
        #expect(
            cache.insert(
                asset,
                forSourceKey: "src-wipe",
                maxPixelSize: 162,
                expectedGeneration: beforeWipe.generation
            ) == false
        )
        #expect(cache.asset(forSourceKey: "src-wipe", maxPixelSize: 162) == nil)

        // Exceeding maxTrackedSourceGenerations rolls wipeGeneration and rejects older tokens.
        let rolloverCache = CoverImageMemoryCache()
        let rolloverKept = rolloverCache.lookup(forSourceKey: "src-rollover-keep", maxPixelSize: 162)
        for index in 0..<CoverImageMemoryCache.maxTrackedSourceGenerations {
            rolloverCache.removeImages(forSourceKey: "src-r-\(index)")
        }
        #expect(
            rolloverCache.insert(
                asset,
                forSourceKey: "src-rollover-keep",
                maxPixelSize: 162,
                expectedGeneration: rolloverKept.generation
            )
        )
        rolloverCache.removeImages(forSourceKey: "src-r-overflow")
        #expect(
            rolloverCache.insert(
                asset,
                forSourceKey: "src-rollover-keep",
                maxPixelSize: 210,
                expectedGeneration: rolloverKept.generation
            ) == false
        )
        #expect(rolloverCache.asset(forSourceKey: "src-rollover-keep", maxPixelSize: 210) == nil)
    }

    @Test
    func cancelledLoadOrFetchCoverAssetDoesNotPopulateMemoryCache() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookCoverFileStore(baseDirectory: tempDir)
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .systemGreen)
        let fileURL = try store.saveCustomCover(bookID: "book-cancelled", jpegData: jpegData)

        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.loadOrFetchCoverAsset(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162)
        }
        let result = await cancelledTask.value

        #expect(result == nil)
        #expect(store.cachedCoverAsset(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
    }

    private func makeTempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "book-cover-store-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCoverURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func pixelDimensions(of image: UIImage) -> (width: Int, height: Int) {
        if let cgImage = image.cgImage {
            return (cgImage.width, cgImage.height)
        }
        return (Int(image.size.width * image.scale), Int(image.size.height * image.scale))
    }
}
