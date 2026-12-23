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

        // A completed wipe invalidates every source token.
        let beforeWipe = cache.lookup(forSourceKey: "src-wipe", maxPixelSize: 162)
        simulateWipe(cache)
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

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 300, height: 450, color: .systemGreen)
        try await withStubRemoteCover(prefix: "pre-cancel", data: jpegData) { remoteURL, requestCount in
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    return nil
                }
            )
            let fileURL = try store.saveCustomCover(bookID: "book-cancelled", jpegData: jpegData)

            let cancelledTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await store.loadOrFetchCoverAssetOutcome(
                    localPath: fileURL.path, remoteURL: remoteURL, maxPixelSize: 162)
            }
            let outcome = await cancelledTask.value

            #expect(outcomeKind(outcome) == .aborted, "Expected aborted outcome for pre-cancelled cover load")
            #expect(decodeCount.withLock { $0 } == 0)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: fileURL.path, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRetriesLocalStampMismatchAndExhaustsWithoutRemoteFallback() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemBlue)
        try await withStubRemoteCover(prefix: "retry-exhaust", data: jpegData) { remoteURL, requestCount in
            // First attempt sees mismatched stamps ("s1" vs "s2"); retry sees matching ("s3" vs "s3").
            let retryStamps = Mutex(["s1", "s2", "s3", "s3"])
            let retryDecodeCount = Mutex(0)
            let retryStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                fileStampProvider: { _ in retryStamps.withLock { $0.isEmpty ? nil : $0.removeFirst() } },
                decodeThumbnailAtURL: { _, _ in
                    retryDecodeCount.withLock { $0 += 1 }
                    return image
                }
            )
            let retryPath = tempDir.appending(path: "Covers/retry.jpg").path
            let retryOutcome = await retryStore.loadOrFetchCoverAssetOutcome(
                localPath: retryPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            guard case let .loaded(retried) = retryOutcome else {
                Issue.record("Expected loaded outcome after local stamp retry")
                return
            }
            #expect(retried.fileStamp == "s3")
            #expect(retryDecodeCount.withLock { $0 } == 2)
            #expect(requestCount() == 0)
            #expect(
                retryStore.cachedCoverAsset(localPath: retryPath, remoteURL: nil, maxPixelSize: 162)?.fileStamp == "s3"
            )

            // Two consecutive mismatches exhaust retries and must not fall through to remoteURL.
            let exhaustStamps = Mutex(["s1", "s2", "s3", "s4"])
            let exhaustDecodeCount = Mutex(0)
            let exhaustStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                fileStampProvider: { _ in exhaustStamps.withLock { $0.isEmpty ? nil : $0.removeFirst() } },
                decodeThumbnailAtURL: { _, _ in
                    exhaustDecodeCount.withLock { $0 += 1 }
                    return image
                }
            )
            let exhaustPath = tempDir.appending(path: "Covers/exhaust.jpg").path
            let exhausted = await exhaustStore.loadOrFetchCoverAssetOutcome(
                localPath: exhaustPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(exhausted) == .aborted, "Expected aborted outcome on exhausted stamp mismatch")
            #expect(exhaustDecodeCount.withLock { $0 } == 2)
            #expect(requestCount() == 0)
            #expect(
                exhaustStore.cachedCoverAsset(localPath: exhaustPath, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsLocalPostDecodeCancellation() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "local-cancel", data: jpegData) { remoteURL, requestCount in
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                fileStampProvider: { _ in "s1" },
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return image
                }
            )
            let localPath = tempDir.appending(path: "Covers/post-decode-cancel.jpg").path
            let outcome = await Task {
                await store.loadOrFetchCoverAssetOutcome(localPath: localPath, remoteURL: remoteURL, maxPixelSize: 162)
            }.value
            #expect(outcomeKind(outcome) == .aborted, "Expected aborted outcome on local post-decode cancellation")
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: localPath, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsCachedRemoteWipeDuringDiskDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "cached-remote-wipe", data: jpegData) { remoteURL, requestCount in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    simulateWipe(memoryCache)
                    return image
                }
            )
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(outcome) == .aborted, "Expected aborted outcome on cached-remote wipe during decode")
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsCachedRemoteCancellationDuringDiskDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "cached-remote-cancel", data: jpegData) { remoteURL, requestCount in
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return image
                }
            )
            let outcome = await Task {
                await store.loadOrFetchCoverAssetOutcome(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162)
            }.value
            #expect(
                outcomeKind(outcome) == .aborted,
                "Expected aborted outcome on cached-remote cancellation during decode"
            )
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetSkipsDownloadWhenWipedDuringDiskLookup() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "disk-miss-wipe", data: jpegData) { remoteURL, requestCount in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    simulateWipe(memoryCache)
                    return nil
                }
            )
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(outcome) == .aborted, "Expected aborted outcome when wiped during disk lookup")
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsPostDownloadSourceInvalidationBeforeDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        let memoryCache = CoverImageMemoryCache()
        // Bump only the source generation so the coordinator still returns .data(jpegData)
        // and BookCoverFileStore's post-download generation check must reject it before decoding (#1548).
        try await withStubRemoteCover(
            prefix: "post-download-gen",
            data: jpegData,
            onRequest: { remoteURL in
                let remoteKey = "remote:\(BookCoverFileStore.normalizedRemoteCacheKey(for: remoteURL))"
                memoryCache.removeImages(forSourceKey: remoteKey)
            }
        ) { remoteURL, requestCount in
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                decodeThumbnailFromData: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    return image
                }
            )
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(
                outcomeKind(outcome) == .aborted,
                "Expected aborted outcome when source generation changes during download"
            )
            #expect(requestCount() == 1)
            #expect(decodeCount.withLock { $0 } == 0)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsWipeDuringDownloadedDataDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "during-decode-wipe", data: jpegData) { remoteURL, _ in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                decodeThumbnailFromData: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    simulateWipe(memoryCache)
                    return image
                }
            )
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(
                outcomeKind(outcome) == .aborted,
                "Expected aborted outcome when wiped during downloaded-data decode"
            )
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRejectsCancellationDuringDownloadedDataDecode() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        try await withStubRemoteCover(prefix: "cancel-decode", data: jpegData) { remoteURL, _ in
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                decodeThumbnailFromData: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return image
                }
            )
            let outcome = await Task {
                await store.loadOrFetchCoverAssetOutcome(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162)
            }.value
            #expect(
                outcomeKind(outcome) == .aborted,
                "Expected aborted outcome when cancelled during downloaded-data decode"
            )
            #expect(decodeCount.withLock { $0 } == 1)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func loadOrFetchCoverAssetRetriesLocalGenerationMismatchOnce() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemBlue)
        try await withStubRemoteCover(prefix: "local-gen-retry", data: jpegData) { remoteURL, requestCount in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                fileStampProvider: { _ in "s1" },
                decodeThumbnailAtURL: { _, _ in
                    let attempt = decodeCount.withLock { count in
                        count += 1
                        return count
                    }
                    if attempt == 1 {
                        simulateWipe(memoryCache)
                    }
                    return image
                }
            )
            let localPath = tempDir.appending(path: "Covers/gen-retry.jpg").path
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: localPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            guard case let .loaded(asset) = outcome else {
                Issue.record("Expected loaded outcome after single local generation mismatch retry")
                return
            }
            #expect(asset.fileStamp == "s1")
            #expect(decodeCount.withLock { $0 } == 2)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: localPath, remoteURL: nil, maxPixelSize: 162)?.fileStamp == "s1")
        }
    }

    @Test
    func loadOrFetchCoverAssetExhaustsLocalGenerationMismatchWithoutRemoteFallback() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemBlue)
        try await withStubRemoteCover(prefix: "local-gen-exhaust", data: jpegData) { remoteURL, requestCount in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                fileStampProvider: { _ in "s1" },
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    simulateWipe(memoryCache)
                    return image
                }
            )
            let localPath = tempDir.appending(path: "Covers/gen-exhaust.jpg").path
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: localPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(
                outcomeKind(outcome) == .aborted,
                "Expected aborted outcome on exhausted local generation mismatch"
            )
            #expect(decodeCount.withLock { $0 } == 2)
            #expect(requestCount() == 0)
            #expect(store.cachedCoverAsset(localPath: localPath, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test
    func remoteDownloadCoordinatorRejectsStaleGenerationBeforeRequest() async throws {
        let tempDir = makeTempDirectory()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemOrange)
        try await withStubRemoteCover(prefix: "coord-stale-gen", data: jpegData) { remoteURL, requestCount in
            let coordinator = RemoteCoverDownloadCoordinator()
            let memoryCache = CoverImageMemoryCache()
            let staleGeneration = memoryCache.wipeGeneration
            simulateWipe(memoryCache)

            let destinationURL = tempDir.appending(path: "stale.img")
            let result = await coordinator.download(
                remoteURL: remoteURL,
                cacheKey: "remote:\(remoteURL.absoluteString)",
                destinationURL: destinationURL,
                session: makeStubSession(),
                expectedWipeGeneration: staleGeneration,
                memoryCache: memoryCache
            )

            #expect(result == .aborted)
            #expect(requestCount() == 0)
            #expect(FileManager.default.fileExists(atPath: destinationURL.path) == false)
        }
    }

    @Test
    func remoteDownloadCoordinatorSkipsDiskWriteWhenWipedBeforePersist() async throws {
        let tempDir = makeTempDirectory()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemOrange)
        let memoryCache = CoverImageMemoryCache()
        try await withStubRemoteCover(
            prefix: "coord-wipe-persist",
            data: jpegData,
            onRequest: { _ in simulateWipe(memoryCache) }
        ) { remoteURL, requestCount in
            let coordinator = RemoteCoverDownloadCoordinator()
            let destinationURL = tempDir.appending(path: "wiped.img")
            let result = await coordinator.download(
                remoteURL: remoteURL,
                cacheKey: "remote:\(remoteURL.absoluteString)",
                destinationURL: destinationURL,
                session: makeStubSession(),
                expectedWipeGeneration: memoryCache.wipeGeneration,
                memoryCache: memoryCache
            )

            #expect(result == .aborted)
            #expect(requestCount() == 1)
            #expect(FileManager.default.fileExists(atPath: destinationURL.path) == false)
        }
    }

    @Test
    func remoteDownloadCoordinatorBlocksNewDownloadsDuringPerformWipe() async throws {
        let tempDir = makeTempDirectory()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemOrange)
        try await withStubRemoteCover(prefix: "coord-during-wipe", data: jpegData) { remoteURL, requestCount in
            let coordinator = RemoteCoverDownloadCoordinator()
            let memoryCache = CoverImageMemoryCache()
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                remoteDownloadCoordinator: coordinator
            )
            let wipeEntered = TestAsyncGate()
            let releaseWipe = TestAsyncGate()
            let wipeTask = Task {
                await coordinator.performWipe {
                    await wipeEntered.open()
                    await releaseWipe.wait()
                }
            }
            await wipeEntered.wait()

            let destinationURL = tempDir.appending(path: "during-wipe.img")
            let directResult = await coordinator.download(
                remoteURL: remoteURL,
                cacheKey: "remote:\(remoteURL.absoluteString)",
                destinationURL: destinationURL,
                session: makeStubSession(),
                expectedWipeGeneration: memoryCache.wipeGeneration,
                memoryCache: memoryCache
            )
            let storeOutcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )

            await releaseWipe.open()
            await wipeTask.value

            #expect(directResult == .aborted)
            #expect(
                outcomeKind(storeOutcome) == .aborted,
                "Expected aborted outcome from BookCoverFileStore while performWipe is active"
            )
            #expect(requestCount() == 0)
            #expect(FileManager.default.fileExists(atPath: destinationURL.path) == false)
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteDownloadCoordinatorDrainsCancelledLastWaiterAcrossOverlappingWipesAndRecovers() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemOrange)
        let remoteURL = try #require(
            URL(string: "https://storage.googleapis.com/covers/coord-drain-\(UUID().uuidString).jpg")
        )
        let fetchStarted = TestAsyncGate()
        let releaseFetch = TestAsyncGate()
        let fetchCalls = Mutex(0)
        let events = Mutex<[String]>([])
        let coordinator = RemoteCoverDownloadCoordinator(fetchData: { request, _ in
            let attempt = fetchCalls.withLock { count in
                count += 1
                return count
            }
            guard let url = request.url,
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else {
                throw URLError(.badURL)
            }
            if attempt == 1 {
                await fetchStarted.open()
                await releaseFetch.wait()
                events.withLock { $0.append("fetch-finished") }
            }
            return (jpegData, response)
        })
        let memoryCache = CoverImageMemoryCache()
        let destinationURL = tempDir.appending(path: "CoverCache/drained.img")

        let waiterTask = Task {
            await coordinator.download(
                remoteURL: remoteURL,
                cacheKey: "remote:\(remoteURL.absoluteString)",
                destinationURL: destinationURL,
                session: makeStubSession(),
                expectedWipeGeneration: memoryCache.wipeGeneration,
                memoryCache: memoryCache
            )
        }
        await fetchStarted.wait()
        waiterTask.cancel()
        #expect(await waiterTask.value == .aborted)

        let wipe1Entered = TestAsyncGate()
        let releaseWipe1 = TestAsyncGate()
        let wipe2Entered = TestAsyncGate()
        let releaseWipe2 = TestAsyncGate()
        let wipe1 = Task {
            await coordinator.performWipe {
                events.withLock { $0.append("wipe1-op") }
                await wipe1Entered.open()
                await releaseWipe1.wait()
            }
        }
        let wipe2 = Task {
            await coordinator.performWipe {
                events.withLock { $0.append("wipe2-op") }
                await wipe2Entered.open()
                await releaseWipe2.wait()
            }
        }
        let releaseAndDrain: @Sendable () async -> Void = {
            await releaseFetch.open()
            await releaseWipe1.open()
            await releaseWipe2.open()
            await wipe1.value
            await wipe2.value
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var observedWipeCount = await coordinator.activeWipeCount
        while observedWipeCount < 2, ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                await releaseAndDrain()
                throw error
            }
            observedWipeCount = await coordinator.activeWipeCount
        }
        if observedWipeCount < 2 {
            await releaseAndDrain()
        }
        try #require(observedWipeCount == 2)
        #expect(events.withLock { $0 }.isEmpty)

        await releaseFetch.open()
        await wipe1Entered.wait()
        await wipe2Entered.wait()
        let recordedEvents = events.withLock { $0 }
        #expect(recordedEvents.first == "fetch-finished")
        #expect(recordedEvents.count == 3)

        await releaseWipe1.open()
        await wipe1.value
        let duringSecondWipe = await coordinator.download(
            remoteURL: remoteURL,
            cacheKey: "remote:\(remoteURL.absoluteString)",
            destinationURL: destinationURL,
            session: makeStubSession(),
            expectedWipeGeneration: memoryCache.wipeGeneration,
            memoryCache: memoryCache
        )
        #expect(duringSecondWipe == .aborted)
        #expect(fetchCalls.withLock { $0 } == 1)
        #expect(FileManager.default.fileExists(atPath: destinationURL.path) == false)

        await releaseWipe2.open()
        await wipe2.value
        let recovered = await coordinator.download(
            remoteURL: remoteURL,
            cacheKey: "remote:\(remoteURL.absoluteString)",
            destinationURL: destinationURL,
            session: makeStubSession(),
            expectedWipeGeneration: memoryCache.wipeGeneration,
            memoryCache: memoryCache
        )
        #expect(recovered == .data(jpegData))
        #expect(fetchCalls.withLock { $0 } == 2)
        #expect(FileManager.default.fileExists(atPath: destinationURL.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteDownloadCoordinatorCancelsInFlightDownloadDuringPerformWipe() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemOrange)
        let remoteURL = try #require(
            URL(string: "https://storage.googleapis.com/covers/coord-cancel-wipe-\(UUID().uuidString).jpg")
        )
        let fetchStarted = TestAsyncGate()
        let releaseFetch = TestAsyncGate()
        let events = Mutex<[String]>([])
        let coordinator = RemoteCoverDownloadCoordinator(fetchData: { request, _ in
            guard let url = request.url,
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else {
                throw URLError(.badURL)
            }
            await fetchStarted.open()
            await releaseFetch.wait()
            events.withLock { $0.append("fetch-finished") }
            return (jpegData, response)
        })
        let memoryCache = CoverImageMemoryCache()
        let destinationURL = tempDir.appending(path: "CoverCache/inflight.img")

        let downloadTask = Task {
            await coordinator.download(
                remoteURL: remoteURL,
                cacheKey: "remote:\(remoteURL.absoluteString)",
                destinationURL: destinationURL,
                session: makeStubSession(),
                expectedWipeGeneration: memoryCache.wipeGeneration,
                memoryCache: memoryCache
            )
        }
        await fetchStarted.wait()

        let wipeTask = Task {
            await coordinator.performWipe {
                events.withLock { $0.append("wipe-op") }
            }
        }
        #expect(await downloadTask.value == .aborted)
        let activeWipes = await coordinator.activeWipeCount
        if activeWipes != 1 {
            await releaseFetch.open()
            await wipeTask.value
        }
        try #require(activeWipes == 1)
        #expect(events.withLock { $0 }.isEmpty)
        await releaseFetch.open()
        await wipeTask.value
        #expect(events.withLock { $0 } == ["fetch-finished", "wipe-op"])
        #expect(FileManager.default.fileExists(atPath: destinationURL.path) == false)
    }

    @Test
    func wipeBlocksDiskReadsAndDoesNotRecreateCoverCache() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemGreen)
        try await withStubRemoteCover(prefix: "wipe-blocks-disk", data: jpegData) { remoteURL, requestCount in
            let memoryCache = CoverImageMemoryCache()
            let decodeCount = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: memoryCache,
                decodeThumbnailAtURL: { _, _ in
                    decodeCount.withLock { $0 += 1 }
                    return nil
                }
            )
            let fileURL = try store.saveCustomCover(bookID: "book-wipe-read", jpegData: jpegData)

            memoryCache.beginWipe()
            defer { memoryCache.endWipe() }

            let localOutcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: fileURL.path,
                remoteURL: nil,
                maxPixelSize: 162
            )
            #expect(outcomeKind(localOutcome) == .aborted, "Expected aborted for local disk read during active wipe")
            let readOnlyRemoteOutcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162,
                allowDownload: false
            )
            #expect(
                outcomeKind(readOnlyRemoteOutcome) == .aborted,
                "Expected aborted for read-only remote load during active wipe"
            )
            let downloadRemoteOutcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162,
                allowDownload: true
            )
            #expect(
                outcomeKind(downloadRemoteOutcome) == .aborted,
                "Expected aborted for remote load with allowDownload true during active wipe"
            )
            #expect(decodeCount.withLock { $0 } == 0)
            #expect(requestCount() == 0)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func wipeAllStoredCoversAbortsInFlightLocalAndCachedRemoteDiskDecodes() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemGreen)

        // Local disk decode pauses inside decodeThumbnailAtURL while wipeAllStoredCovers runs.
        let localDecodeEntered = TestAsyncGate()
        let releaseLocalDecode = TestAsyncGate()
        let localDecodeCount = Mutex(0)
        let localStore = BookCoverFileStore(
            baseDirectory: tempDir,
            urlSession: makeStubSession(),
            decodeThumbnailAtURL: { url, maxPixelSize in
                let attempt = localDecodeCount.withLock { count in
                    count += 1
                    return count
                }
                let decoded = BookCoverFileStore.decodeThumbnail(at: url, maxPixelSize: maxPixelSize)
                if attempt == 1 {
                    await localDecodeEntered.open()
                    await releaseLocalDecode.wait()
                }
                return decoded
            }
        )
        let localFileURL = try localStore.saveCustomCover(bookID: "book-local-decode-race", jpegData: jpegData)
        let localLoadTask = Task {
            await localStore.loadOrFetchCoverAssetOutcome(
                localPath: localFileURL.path,
                remoteURL: nil,
                maxPixelSize: 162
            )
        }
        await localDecodeEntered.wait()
        await localStore.wipeAllStoredCovers()
        await releaseLocalDecode.open()
        let localOutcome = await localLoadTask.value
        #expect(outcomeKind(localOutcome) == .aborted)
        // Attempt 2 retries once after the wipe ends, sees the deleted file, and returns .aborted.
        #expect(localDecodeCount.withLock { $0 } == 2)
        #expect(localStore.cachedCoverAsset(localPath: localFileURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "Covers").path) == false)
        #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)

        // Seed CoverCache, then pause cached-remote disk decode while wipeAllStoredCovers runs.
        try await withStubRemoteCover(prefix: "cached-remote-decode-race", data: jpegData) { remoteURL, requestCount in
            let seedStore = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
            let seededOutcome = await seedStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            try #require(outcomeKind(seededOutcome) == .loaded)
            try #require(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path))
            try #require(requestCount() == 1)

            let remoteDecodeEntered = TestAsyncGate()
            let releaseRemoteDecode = TestAsyncGate()
            let remoteDecodeCount = Mutex(0)
            let remoteDecodeReturnedImage = Mutex(false)
            let remoteStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                decodeThumbnailAtURL: { url, maxPixelSize in
                    remoteDecodeCount.withLock { $0 += 1 }
                    let decoded = BookCoverFileStore.decodeThumbnail(at: url, maxPixelSize: maxPixelSize)
                    if decoded != nil {
                        remoteDecodeReturnedImage.withLock { $0 = true }
                    }
                    await remoteDecodeEntered.open()
                    await releaseRemoteDecode.wait()
                    return decoded
                }
            )
            let remoteLoadTask = Task {
                await remoteStore.loadOrFetchCoverAssetOutcome(
                    localPath: nil,
                    remoteURL: remoteURL,
                    maxPixelSize: 162
                )
            }
            await remoteDecodeEntered.wait()
            await remoteStore.wipeAllStoredCovers()
            await releaseRemoteDecode.open()
            let remoteOutcome = await remoteLoadTask.value
            #expect(outcomeKind(remoteOutcome) == .aborted)
            #expect(remoteDecodeCount.withLock { $0 } == 1)
            #expect(remoteDecodeReturnedImage.withLock { $0 })
            #expect(requestCount() == 1)
            #expect(remoteStore.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }
    }

    @Test
    func wipeAllStoredCoversAllowsPostWipeSaveAndLoadRecovery() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemBlue)
        let store = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let firstURL = try store.saveCustomCover(bookID: "book-before-wipe", jpegData: jpegData)
        let firstOutcome = await store.loadOrFetchCoverAssetOutcome(
            localPath: firstURL.path,
            remoteURL: nil,
            maxPixelSize: 162
        )
        try #require(outcomeKind(firstOutcome) == .loaded)

        await store.wipeAllStoredCovers()

        let deletedOutcome = await store.loadOrFetchCoverAssetOutcome(
            localPath: firstURL.path,
            remoteURL: nil,
            maxPixelSize: 162
        )
        #expect(outcomeKind(deletedOutcome) == .missingOrUnreadable)
        #expect(store.cachedCoverAsset(localPath: firstURL.path, remoteURL: nil, maxPixelSize: 162) == nil)

        let secondURL = try store.saveCustomCover(bookID: "book-after-wipe", jpegData: jpegData)
        let recoveredOutcome = await store.loadOrFetchCoverAssetOutcome(
            localPath: secondURL.path,
            remoteURL: nil,
            maxPixelSize: 162
        )
        #expect(outcomeKind(recoveredOutcome) == .loaded)
        #expect(store.cachedCoverAsset(localPath: secondURL.path, remoteURL: nil, maxPixelSize: 162) != nil)
    }

    @Test
    func coverImageMemoryCacheOverlappingWipesStayActiveUntilLastEndWipe() throws {
        let image = try #require(UIImage(systemName: "book"))
        let asset = LoadedCoverAsset(image: image, fileStamp: "s1")
        let cache = CoverImageMemoryCache()

        #expect(cache.isWipeActive == false)
        cache.beginWipe()
        cache.beginWipe()
        #expect(cache.isWipeActive)

        cache.endWipe()
        #expect(cache.isWipeActive)
        let duringWipe = cache.lookup(forSourceKey: "src-overlap", maxPixelSize: 162)
        #expect(duringWipe.isWiping)
        #expect(
            cache.insert(
                asset,
                forSourceKey: "src-overlap",
                maxPixelSize: 162,
                expectedGeneration: duringWipe.generation
            ) == false
        )

        cache.endWipe()
        #expect(cache.isWipeActive == false)
        let afterWipe = cache.lookup(forSourceKey: "src-overlap", maxPixelSize: 162)
        #expect(afterWipe.isWiping == false)
        #expect(
            cache.insert(
                asset,
                forSourceKey: "src-overlap",
                maxPixelSize: 162,
                expectedGeneration: afterWipe.generation
            )
        )
        #expect(cache.asset(forSourceKey: "src-overlap", maxPixelSize: 162) != nil)
    }

    @Test
    func loadOrFetchCoverAssetAbortsWhenLocalDecodeFailsDuringWipeOrInvalidation() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        let localPath = tempDir.appending(path: "Covers/failing-decode.jpg").path

        // Active wipe during a failing local decode with no remote fallback returns .aborted.
        let activeWipeMemory = CoverImageMemoryCache()
        let activeWipeStore = BookCoverFileStore(
            baseDirectory: tempDir,
            urlSession: makeStubSession(),
            memoryCache: activeWipeMemory,
            decodeThumbnailAtURL: { _, _ in
                activeWipeMemory.beginWipe()
                return nil
            }
        )
        let activeWipeOutcome = await activeWipeStore.loadOrFetchCoverAssetOutcome(
            localPath: localPath,
            remoteURL: nil,
            maxPixelSize: 162
        )
        activeWipeMemory.endWipe()
        #expect(outcomeKind(activeWipeOutcome) == .aborted)

        // Completed wipe during a failing local decode skips the remote fallback and returns .aborted.
        let expectedLocalPath = URL(fileURLWithPath: localPath).standardized.path
        try await withStubRemoteCover(prefix: "local-fail-wipe", data: jpegData) { remoteURL, requestCount in
            let completedWipeMemory = CoverImageMemoryCache()
            let decodedPaths = Mutex<[String]>([])
            let completedWipeStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: completedWipeMemory,
                decodeThumbnailAtURL: { url, _ in
                    let standardizedPath = url.standardized.path
                    decodedPaths.withLock { $0.append(standardizedPath) }
                    if standardizedPath == expectedLocalPath {
                        simulateWipe(completedWipeMemory)
                    }
                    return nil
                }
            )
            let outcome = await completedWipeStore.loadOrFetchCoverAssetOutcome(
                localPath: localPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(outcome) == .aborted)
            #expect(decodedPaths.withLock { $0 } == [expectedLocalPath])
            #expect(requestCount() == 0)
            #expect(
                completedWipeStore.cachedCoverAsset(localPath: localPath, remoteURL: remoteURL, maxPixelSize: 162)
                    == nil)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }

        // Local source invalidation during a failing local decode skips the remote fallback and returns .aborted.
        try await withStubRemoteCover(prefix: "local-fail-invalidate", data: jpegData) { remoteURL, requestCount in
            let invalidatedMemory = CoverImageMemoryCache()
            let localKey = "local:\(expectedLocalPath)"
            let decodedPaths = Mutex<[String]>([])
            let invalidatedStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: invalidatedMemory,
                decodeThumbnailAtURL: { url, _ in
                    let standardizedPath = url.standardized.path
                    decodedPaths.withLock { $0.append(standardizedPath) }
                    if standardizedPath == expectedLocalPath {
                        invalidatedMemory.removeImages(forSourceKey: localKey)
                    }
                    return nil
                }
            )
            let outcome = await invalidatedStore.loadOrFetchCoverAssetOutcome(
                localPath: localPath,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(outcome) == .aborted)
            #expect(decodedPaths.withLock { $0 } == [expectedLocalPath])
            #expect(requestCount() == 0)
            #expect(
                invalidatedStore.cachedCoverAsset(localPath: localPath, remoteURL: remoteURL, maxPixelSize: 162) == nil)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }
    }

    @Test
    func loadOrFetchCoverAssetOutcomeDistinguishesMissingFromAborted() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let image = try #require(UIImage(systemName: "book"))
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)
        let missingPath = tempDir.appending(path: "Covers/missing.jpg").path
        let missingStore = BookCoverFileStore(baseDirectory: tempDir, urlSession: makeStubSession())
        let missingOutcome = await missingStore.loadOrFetchCoverAssetOutcome(
            localPath: missingPath,
            remoteURL: nil,
            maxPixelSize: 162
        )
        #expect(
            outcomeKind(missingOutcome) == .missingOrUnreadable,
            "Expected missingOrUnreadable outcome for missing local file"
        )

        let changingStamps = Mutex(["s1", "s2", "s3", "s4"])
        let stampExhaustStore = BookCoverFileStore(
            baseDirectory: tempDir,
            urlSession: makeStubSession(),
            fileStampProvider: { _ in changingStamps.withLock { $0.isEmpty ? nil : $0.removeFirst() } },
            decodeThumbnailAtURL: { _, _ in image }
        )
        let stampOutcome = await stampExhaustStore.loadOrFetchCoverAssetOutcome(
            localPath: missingPath,
            remoteURL: nil,
            maxPixelSize: 162
        )
        #expect(outcomeKind(stampOutcome) == .aborted, "Expected aborted outcome for exhausted stamp mismatch")

        let cancelStore = BookCoverFileStore(
            baseDirectory: tempDir,
            urlSession: makeStubSession(),
            fileStampProvider: { _ in "s1" },
            decodeThumbnailAtURL: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return image
            }
        )
        let cancelOutcome = await Task {
            await cancelStore.loadOrFetchCoverAssetOutcome(localPath: missingPath, remoteURL: nil, maxPixelSize: 162)
        }.value
        #expect(outcomeKind(cancelOutcome) == .aborted, "Expected aborted outcome for local post-decode cancellation")

        // Remote allowDownload: false returns .missingOrUnreadable when uncached and not cancelled/wiped.
        try await withStubRemoteCover(prefix: "remote-outcome", data: jpegData) { remoteURL, requestCount in
            let readOnlyOutcome = await missingStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162,
                allowDownload: false
            )
            #expect(
                outcomeKind(readOnlyOutcome) == .missingOrUnreadable,
                "Expected missingOrUnreadable for uncached remote URL with allowDownload false"
            )
            #expect(requestCount() == 0)

            // Remote allowDownload: false returns .aborted if wiped during disk lookup.
            let wipedReadOnlyMemory = CoverImageMemoryCache()
            let wipedReadOnlyStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: wipedReadOnlyMemory,
                decodeThumbnailAtURL: { _, _ in
                    simulateWipe(wipedReadOnlyMemory)
                    return nil
                }
            )
            let wipedReadOnlyOutcome = await wipedReadOnlyStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162,
                allowDownload: false
            )
            #expect(
                outcomeKind(wipedReadOnlyOutcome) == .aborted,
                "Expected aborted when wiped during disk lookup with allowDownload false"
            )

            // Remote allowDownload: false returns .aborted if cancelled during disk lookup.
            let cancelledReadOnlyStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                decodeThumbnailAtURL: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return nil
                }
            )
            let cancelledReadOnlyOutcome = await Task {
                await cancelledReadOnlyStore.loadOrFetchCoverAssetOutcome(
                    localPath: nil,
                    remoteURL: remoteURL,
                    maxPixelSize: 162,
                    allowDownload: false
                )
            }.value
            #expect(
                outcomeKind(cancelledReadOnlyOutcome) == .aborted,
                "Expected aborted when cancelled during disk lookup with allowDownload false"
            )
            #expect(requestCount() == 0)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }

        // Remote HTTP 404 with valid JPEG body must reject by status code, not image decoding (#1558).
        try await withStubRemoteCover(prefix: "not-found", statusCode: 404, data: jpegData) {
            notFoundURL, requestCount in
            let notFoundOutcome = await missingStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: notFoundURL,
                maxPixelSize: 162
            )
            #expect(
                outcomeKind(notFoundOutcome) == .missingOrUnreadable,
                "Expected missingOrUnreadable outcome for HTTP 404 remote cover"
            )
            #expect(requestCount() == 1)
            #expect(missingStore.cachedCoverAsset(localPath: nil, remoteURL: notFoundURL, maxPixelSize: 162) == nil)
        }

        // Corrupt HTTP 200 payload returns .missingOrUnreadable (#1566).
        try await withStubRemoteCover(
            prefix: "corrupt-200",
            statusCode: 200,
            data: Data("not-an-image".utf8)
        ) { corruptURL, requestCount in
            let corruptOutcome = await missingStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: corruptURL,
                maxPixelSize: 162
            )
            #expect(
                outcomeKind(corruptOutcome) == .missingOrUnreadable,
                "Expected missingOrUnreadable outcome for corrupt HTTP 200 payload"
            )
            #expect(requestCount() == 1)
            #expect(missingStore.cachedCoverAsset(localPath: nil, remoteURL: corruptURL, maxPixelSize: 162) == nil)
        }

        // fetchAndPersist catch branch classifies cancellation errors as .aborted and other errors as .missingOrUnreadable (#1566).
        let remoteErrorURL = try #require(
            URL(string: "https://storage.googleapis.com/covers/error-classify-\(UUID().uuidString).jpg")
        )
        let errorCases: [(name: String, error: any Error & Sendable, expected: OutcomeKind)] = [
            ("CancellationError", CancellationError(), .aborted),
            ("URLError.cancelled", URLError(.cancelled), .aborted),
            ("URLError.badServerResponse", URLError(.badServerResponse), .missingOrUnreadable),
        ]
        for testCase in errorCases {
            let fetchCalls = Mutex(0)
            let store = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                remoteDownloadCoordinator: RemoteCoverDownloadCoordinator(fetchData: { _, _ in
                    fetchCalls.withLock { $0 += 1 }
                    throw testCase.error
                })
            )
            let outcome = await store.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteErrorURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(outcome) == testCase.expected, "Unexpected outcome for \(testCase.name)")
            #expect(fetchCalls.withLock { $0 } == 1, "Expected one fetchData call for \(testCase.name)")
            #expect(store.cachedCoverAsset(localPath: nil, remoteURL: remoteErrorURL, maxPixelSize: 162) == nil)
        }
        #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)

        // Remote download aborted by wipe returns .aborted instead of .missingOrUnreadable.
        let wipeDuringRemoteMemory = CoverImageMemoryCache()
        try await withStubRemoteCover(
            prefix: "remote-wipe-aborted",
            data: jpegData,
            onRequest: { _ in simulateWipe(wipeDuringRemoteMemory) }
        ) { remoteURL, requestCount in
            let wipeStore = BookCoverFileStore(
                baseDirectory: tempDir,
                urlSession: makeStubSession(),
                memoryCache: wipeDuringRemoteMemory
            )
            let wipeOutcome = await wipeStore.loadOrFetchCoverAssetOutcome(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: 162
            )
            #expect(outcomeKind(wipeOutcome) == .aborted, "Expected aborted outcome when remote download is wiped")
            #expect(requestCount() == 1)
            #expect(wipeStore.cachedCoverAsset(localPath: nil, remoteURL: remoteURL, maxPixelSize: 162) == nil)
            #expect(FileManager.default.fileExists(atPath: tempDir.appending(path: "CoverCache").path) == false)
        }
    }

    private enum OutcomeKind: Equatable {
        case loaded
        case missingOrUnreadable
        case aborted
    }

    private func outcomeKind(_ outcome: CoverAssetLoadOutcome) -> OutcomeKind {
        switch outcome {
        case .loaded: .loaded
        case .missingOrUnreadable: .missingOrUnreadable
        case .aborted: .aborted
        }
    }

    private func simulateWipe(_ cache: CoverImageMemoryCache) {
        cache.beginWipe()
        cache.endWipe()
    }

    private func withStubRemoteCover(
        prefix: String,
        statusCode: Int = 200,
        data: Data,
        onRequest: (@Sendable (URL) -> Void)? = nil,
        _ body: (_ remoteURL: URL, _ requestCount: @Sendable () -> Int) async throws -> Void
    ) async throws {
        let remoteURL = try #require(
            URL(string: "https://storage.googleapis.com/covers/\(prefix)-\(UUID().uuidString).jpg")
        )
        let requestCount = Mutex(0)
        StubCoverURLProtocol.handlers.withLock {
            $0[remoteURL.absoluteString] = { _ in
                requestCount.withLock { $0 += 1 }
                onRequest?(remoteURL)
                return (statusCode, data)
            }
        }
        defer {
            StubCoverURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: remoteURL.absoluteString) }
        }
        try await body(remoteURL, { requestCount.withLock { $0 } })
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
