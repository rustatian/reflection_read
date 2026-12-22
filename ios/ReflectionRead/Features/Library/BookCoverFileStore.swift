import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UIKit
import UniformTypeIdentifiers

final class LoadedCoverAsset: Sendable {
    let image: UIImage
    let fileStamp: String?

    init(image: UIImage, fileStamp: String?) {
        self.image = image
        self.fileStamp = fileStamp
    }
}

struct BookCoverFileStore: Sendable {
    static let maxCoverBytes = 5 * 1024 * 1024
    static let shared = BookCoverFileStore()

    private let baseDirectoryOverride: URL?
    private let urlSession: URLSession
    private let paletteCache: BookCoverPaletteCache
    private let applyFileProtection: @Sendable (URL) throws -> Void
    private let memoryCache: CoverImageMemoryCache
    private let fileStampProvider: @Sendable (String) -> String?
    private let decodeThumbnailAtURL: @Sendable (URL, Int) -> UIImage?
    private let decodeThumbnailFromData: @Sendable (Data, Int) -> UIImage?
    private let remoteDownloadCoordinator = RemoteCoverDownloadCoordinator()

    init(
        baseDirectory: URL? = nil,
        urlSession: URLSession = .shared,
        paletteCache: BookCoverPaletteCache = .shared,
        applyFileProtection: @escaping @Sendable (URL) throws -> Void = LocalMediaFileProtection.apply(to:),
        memoryCache: CoverImageMemoryCache = CoverImageMemoryCache(),
        fileStampProvider: @escaping @Sendable (String) -> String? = BookCoverPaletteCache.localFileStamp(forPath:),
        decodeThumbnailAtURL: @escaping @Sendable (URL, Int) -> UIImage? = BookCoverFileStore.decodeThumbnail(
            at:maxPixelSize:
        ),
        decodeThumbnailFromData: @escaping @Sendable (Data, Int) -> UIImage? = BookCoverFileStore.decodeThumbnail(
            from:maxPixelSize:
        )
    ) {
        self.baseDirectoryOverride = baseDirectory
        self.urlSession = urlSession
        self.paletteCache = paletteCache
        self.applyFileProtection = applyFileProtection
        self.memoryCache = memoryCache
        self.fileStampProvider = fileStampProvider
        self.decodeThumbnailAtURL = decodeThumbnailAtURL
        self.decodeThumbnailFromData = decodeThumbnailFromData
    }

    func saveCustomCover(bookID: String, jpegData: Data) throws -> URL {
        let fileURL = try customCoverFileURL(bookID: bookID)
        try jpegData.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer {
            invalidateCache(forLocalPath: fileURL.path)
            paletteCache.invalidate(bookID: bookID)
        }
        try applyFileProtection(fileURL)
        return fileURL
    }

    func customCoverFileURL(bookID: String) throws -> URL {
        let directory = try customCoversDirectory(create: true)
        return directory.appending(path: "\(bookID).jpg")
    }

    func saveAvatar(userID: String, jpegData: Data) throws -> URL {
        let fileURL = try avatarFileURL(userID: userID)
        try jpegData.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try LocalMediaFileProtection.apply(to: fileURL)
        invalidateCache(forLocalPath: fileURL.path)
        return fileURL
    }

    func avatarFileURL(userID: String) throws -> URL {
        let directory = try avatarsDirectory(create: true)
        return directory.appending(path: "\(userID).jpg")
    }

    func applyProtection(to url: URL) throws {
        try LocalMediaFileProtection.apply(to: url)
    }

    nonisolated func wipeAllStoredCovers() async {
        await remoteDownloadCoordinator.cancelAllDownloads()
        let fileManager = FileManager.default
        for directory in [
            try? customCoversDirectory(create: false),
            try? remoteCacheDirectory(create: false),
            try? avatarsDirectory(create: false),
        ].compactMap({ $0 }) {
            try? fileManager.removeItem(at: directory)
        }
        memoryCache.removeAll()
        paletteCache.removeAll()
    }

    nonisolated func cachedCoverImage(
        localPath: String?,
        remoteURL: URL?,
        maxPixelSize: Int = 420
    ) -> UIImage? {
        cachedCoverAsset(localPath: localPath, remoteURL: remoteURL, maxPixelSize: maxPixelSize)?.image
    }

    nonisolated func cachedCoverAsset(
        localPath: String?,
        remoteURL: URL?,
        maxPixelSize: Int = 420
    ) -> LoadedCoverAsset? {
        let boundedPixelSize = max(1, maxPixelSize)
        if let localPath, !localPath.isEmpty {
            let sourceKey = Self.localSourceKey(forPath: localPath)
            if let asset = memoryCache.asset(forSourceKey: sourceKey, maxPixelSize: boundedPixelSize) {
                return asset
            }
        }
        if let remoteURL {
            let sourceKey = Self.remoteSourceKey(for: remoteURL)
            if let asset = memoryCache.asset(forSourceKey: sourceKey, maxPixelSize: boundedPixelSize) {
                return asset
            }
        }
        return nil
    }

    nonisolated func invalidateCache(forLocalPath path: String) {
        guard !path.isEmpty else { return }
        memoryCache.removeImages(forSourceKey: Self.localSourceKey(forPath: path))
    }

    nonisolated static func normalizeCoverJPEG(
        from data: Data,
        maxDimension: CGFloat = 800,
        compressionQuality: CGFloat = 0.82
    ) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cgImage = createThumbnailCGImage(
                from: source,
                maxPixelSize: Int(maxDimension),
                cacheImmediately: false
            )
        else {
            return nil
        }

        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else {
            return nil
        }

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        let result = output as Data
        return result.count <= maxCoverBytes ? result : nil
    }

    nonisolated func loadOrFetchCoverImage(
        localPath: String?,
        remoteURL: URL?,
        maxPixelSize: Int = 420,
        allowDownload: Bool = true
    ) async -> UIImage? {
        await loadOrFetchCoverAsset(
            localPath: localPath,
            remoteURL: remoteURL,
            maxPixelSize: maxPixelSize,
            allowDownload: allowDownload
        )?.image
    }

    @concurrent
    func loadOrFetchCoverAsset(
        localPath: String?,
        remoteURL: URL?,
        maxPixelSize: Int = 420,
        allowDownload: Bool = true
    ) async -> LoadedCoverAsset? {
        let boundedPixelSize = max(1, maxPixelSize)

        if let localPath, !localPath.isEmpty {
            let localKey = Self.localSourceKey(forPath: localPath)
            let localURL = URL(fileURLWithPath: localPath)
            var localDecodeSucceeded = false
            for _ in 0..<2 {
                guard !Task.isCancelled else { return nil }
                let lookup = memoryCache.lookup(forSourceKey: localKey, maxPixelSize: boundedPixelSize)
                if let cached = lookup.asset {
                    return cached
                }
                let stampBefore = fileStampProvider(localURL.path)
                guard let image = decodeThumbnailAtURL(localURL, boundedPixelSize) else {
                    break
                }
                localDecodeSucceeded = true
                guard !Task.isCancelled else { return nil }
                let stampAfter = fileStampProvider(localURL.path)
                if let stampBefore, stampBefore == stampAfter {
                    let asset = LoadedCoverAsset(image: image, fileStamp: stampBefore)
                    if memoryCache.insert(
                        asset,
                        forSourceKey: localKey,
                        maxPixelSize: boundedPixelSize,
                        expectedGeneration: lookup.generation
                    ) {
                        return asset
                    }
                }
            }
            if localDecodeSucceeded {
                return nil
            }
        }

        guard !Task.isCancelled, let remoteURL else { return nil }
        let remoteKey = Self.remoteSourceKey(for: remoteURL)
        let remoteLookup = memoryCache.lookup(forSourceKey: remoteKey, maxPixelSize: boundedPixelSize)
        if let cached = remoteLookup.asset {
            return cached
        }

        let cachedURL = cachedFileURL(for: remoteURL)
        if let cachedURL,
            let image = decodeThumbnailAtURL(cachedURL, boundedPixelSize)
        {
            guard !Task.isCancelled else { return nil }
            let asset = LoadedCoverAsset(image: image, fileStamp: nil)
            guard
                memoryCache.insert(
                    asset,
                    forSourceKey: remoteKey,
                    maxPixelSize: boundedPixelSize,
                    expectedGeneration: remoteLookup.generation
                )
            else {
                return nil
            }
            return asset
        }

        guard allowDownload, !Task.isCancelled else { return nil }
        guard
            memoryCache.lookup(forSourceKey: remoteKey, maxPixelSize: boundedPixelSize).generation
                == remoteLookup.generation
        else {
            return nil
        }
        guard
            let data = await remoteDownloadCoordinator.download(
                remoteURL: remoteURL,
                cacheKey: remoteKey,
                destinationURL: cachedURL,
                session: urlSession
            )
        else {
            return nil
        }

        guard !Task.isCancelled else { return nil }
        let postDownloadLookup = memoryCache.lookup(forSourceKey: remoteKey, maxPixelSize: boundedPixelSize)
        guard postDownloadLookup.generation == remoteLookup.generation else { return nil }
        if let cached = postDownloadLookup.asset {
            return cached
        }
        guard let image = decodeThumbnailFromData(data, boundedPixelSize) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let asset = LoadedCoverAsset(image: image, fileStamp: nil)
        guard
            memoryCache.insert(
                asset,
                forSourceKey: remoteKey,
                maxPixelSize: boundedPixelSize,
                expectedGeneration: remoteLookup.generation
            )
        else {
            return nil
        }
        return asset
    }

    nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int = 420) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    @concurrent
    static func decodeThumbnailAsync(from data: Data, maxPixelSize: Int = 420) async -> UIImage? {
        decodeThumbnail(from: data, maxPixelSize: maxPixelSize)
    }

    nonisolated static func decodeThumbnail(at fileURL: URL, maxPixelSize: Int) -> UIImage? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
            let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil)
        else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func createThumbnail(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        guard
            let cgImage = createThumbnailCGImage(
                from: source,
                maxPixelSize: maxPixelSize,
                cacheImmediately: true
            )
        else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private nonisolated static func createThumbnailCGImage(
        from source: CGImageSource,
        maxPixelSize: Int,
        cacheImmediately: Bool
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: cacheImmediately,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func localSourceKey(forPath path: String) -> String {
        let normalizedPath = URL(fileURLWithPath: path).standardized.path
        return "local:\(normalizedPath)"
    }

    private nonisolated static func remoteSourceKey(for remoteURL: URL) -> String {
        "remote:\(normalizedRemoteCacheKey(for: remoteURL))"
    }

    nonisolated static func normalizedRemoteCacheKey(for remoteURL: URL) -> String {
        // Exclude rotating signed URL query parameters so renewed signed GET URLs reuse the same cached cover.
        if var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            return components.string ?? remoteURL.absoluteString
        }
        return remoteURL.absoluteString
    }

    private nonisolated func customCoversDirectory(create: Bool) throws -> URL {
        try resolveDirectory(
            subdirectory: "Covers",
            searchPath: .applicationSupportDirectory,
            create: create
        )
    }

    private nonisolated func avatarsDirectory(create: Bool) throws -> URL {
        try resolveDirectory(
            subdirectory: "Avatars",
            searchPath: .applicationSupportDirectory,
            create: create
        )
    }

    private nonisolated func remoteCacheDirectory(create: Bool) throws -> URL {
        try resolveDirectory(
            subdirectory: "CoverCache",
            searchPath: .cachesDirectory,
            create: create
        )
    }

    private nonisolated func resolveDirectory(
        subdirectory: String,
        searchPath: FileManager.SearchPathDirectory,
        create: Bool
    ) throws -> URL {
        let directory: URL
        if let baseDirectoryOverride {
            directory = baseDirectoryOverride.appending(path: subdirectory, directoryHint: .isDirectory)
        } else {
            let base = try FileManager.default.url(
                for: searchPath,
                in: .userDomainMask,
                appropriateFor: nil,
                create: create
            )
            directory = base.appending(path: "ReflectionRead/\(subdirectory)", directoryHint: .isDirectory)
        }
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    private nonisolated func cachedFileURL(for remoteURL: URL) -> URL? {
        guard let directory = try? remoteCacheDirectory(create: true) else { return nil }
        let cacheKey = Self.normalizedRemoteCacheKey(for: remoteURL)
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(name).img")
    }
}

final class CoverImageMemoryCache: @unchecked Sendable {
    struct GenerationToken: Sendable, Equatable {
        let wipe: UInt64
        let source: UInt64
    }

    private struct State: Sendable {
        var keysBySource: [String: Set<String>] = [:]
        var sourceInsertionOrder: [String] = []
        var wipeGeneration: UInt64 = 0
        var sourceGenerations: [String: UInt64] = [:]
    }

    private static let maxTrackedSources = 512
    static let maxTrackedSourceGenerations = 1024

    private let cache: NSCache<NSString, LoadedCoverAsset>
    private let state = Mutex(State())

    init() {
        let cache = NSCache<NSString, LoadedCoverAsset>()
        cache.countLimit = 256
        cache.totalCostLimit = 48 * 1024 * 1024
        self.cache = cache
    }

    func lookup(
        forSourceKey sourceKey: String,
        maxPixelSize: Int
    ) -> (asset: LoadedCoverAsset?, generation: GenerationToken) {
        let key = Self.cacheKey(sourceKey: sourceKey, maxPixelSize: maxPixelSize) as NSString
        return state.withLock { state in
            let token = GenerationToken(
                wipe: state.wipeGeneration,
                source: state.sourceGenerations[sourceKey, default: 0]
            )
            return (cache.object(forKey: key), token)
        }
    }

    func asset(forSourceKey sourceKey: String, maxPixelSize: Int) -> LoadedCoverAsset? {
        lookup(forSourceKey: sourceKey, maxPixelSize: maxPixelSize).asset
    }

    func insert(
        _ asset: LoadedCoverAsset,
        forSourceKey sourceKey: String,
        maxPixelSize: Int,
        expectedGeneration: GenerationToken
    ) -> Bool {
        let key = Self.cacheKey(sourceKey: sourceKey, maxPixelSize: maxPixelSize)
        let cost = Self.decodedByteCost(for: asset.image)
        return state.withLock { state in
            let current = GenerationToken(
                wipe: state.wipeGeneration,
                source: state.sourceGenerations[sourceKey, default: 0]
            )
            guard expectedGeneration == current else {
                return false
            }
            if state.keysBySource[sourceKey] == nil {
                state.sourceInsertionOrder.append(sourceKey)
                while state.sourceInsertionOrder.count > Self.maxTrackedSources {
                    let evictedSource = state.sourceInsertionOrder.removeFirst()
                    if let evictedKeys = state.keysBySource.removeValue(forKey: evictedSource) {
                        for evictedKey in evictedKeys {
                            cache.removeObject(forKey: evictedKey as NSString)
                        }
                    }
                }
            }
            state.keysBySource[sourceKey, default: []].insert(key)
            cache.setObject(asset, forKey: key as NSString, cost: cost)
            return true
        }
    }

    func removeImages(forSourceKey sourceKey: String) {
        state.withLock { state in
            if state.sourceGenerations[sourceKey] == nil,
                state.sourceGenerations.count >= Self.maxTrackedSourceGenerations
            {
                state.wipeGeneration &+= 1
                state.sourceGenerations.removeAll()
            }
            state.sourceGenerations[sourceKey, default: 0] &+= 1
            if let keys = state.keysBySource.removeValue(forKey: sourceKey) {
                for key in keys {
                    cache.removeObject(forKey: key as NSString)
                }
            }
            state.sourceInsertionOrder.removeAll { $0 == sourceKey }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.wipeGeneration &+= 1
            state.sourceGenerations.removeAll()
            state.keysBySource.removeAll()
            state.sourceInsertionOrder.removeAll()
            cache.removeAllObjects()
        }
    }

    private static func cacheKey(sourceKey: String, maxPixelSize: Int) -> String {
        "\(sourceKey)#\(maxPixelSize)"
    }

    private static func decodedByteCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let width = Int((image.size.width * image.scale).rounded(.up))
        let height = Int((image.size.height * image.scale).rounded(.up))
        return max(1, width * height * 4)
    }
}

private actor RemoteCoverDownloadCoordinator {
    private struct InFlightEntry {
        let attemptID: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
    }

    private var inFlight: [String: InFlightEntry] = [:]

    func download(
        remoteURL: URL,
        cacheKey: String,
        destinationURL: URL?,
        session: URLSession
    ) async -> Data? {
        if Task.isCancelled { return nil }

        let waiterID = UUID()
        let attemptID = ensureEntry(
            remoteURL: remoteURL,
            cacheKey: cacheKey,
            destinationURL: destinationURL,
            session: session
        )

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerWaiter(
                    waiterID,
                    continuation: continuation,
                    cacheKey: cacheKey,
                    attemptID: attemptID
                )
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(waiterID, for: cacheKey, attemptID: attemptID)
            }
        }
    }

    private func ensureEntry(
        remoteURL: URL,
        cacheKey: String,
        destinationURL: URL?,
        session: URLSession
    ) -> UUID {
        if let existing = inFlight[cacheKey] {
            return existing.attemptID
        }
        let attemptID = UUID()
        let task = Task<Void, Never> {
            let data = await Self.fetchAndPersist(
                remoteURL: remoteURL,
                destinationURL: destinationURL,
                session: session
            )
            self.finishAttempt(cacheKey: cacheKey, attemptID: attemptID, data: data)
        }
        inFlight[cacheKey] = InFlightEntry(attemptID: attemptID, task: task, waiters: [:])
        return attemptID
    }

    private func registerWaiter(
        _ waiterID: UUID,
        continuation: CheckedContinuation<Data?, Never>,
        cacheKey: String,
        attemptID: UUID
    ) {
        if Task.isCancelled {
            continuation.resume(returning: nil)
            cancelWaiter(waiterID, for: cacheKey, attemptID: attemptID)
            return
        }
        guard var entry = inFlight[cacheKey], entry.attemptID == attemptID else {
            continuation.resume(returning: nil)
            return
        }
        entry.waiters[waiterID] = continuation
        inFlight[cacheKey] = entry
    }

    private func cancelWaiter(_ waiterID: UUID, for cacheKey: String, attemptID: UUID) {
        guard var entry = inFlight[cacheKey], entry.attemptID == attemptID else {
            return
        }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: nil)
        }
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: cacheKey)
            entry.task.cancel()
        } else {
            inFlight[cacheKey] = entry
        }
    }

    func cancelAllDownloads() async {
        let entries = Array(inFlight.values)
        inFlight.removeAll()
        for entry in entries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(returning: nil)
            }
        }
        for entry in entries {
            _ = await entry.task.value
        }
    }

    private func finishAttempt(cacheKey: String, attemptID: UUID, data: Data?) {
        guard let entry = inFlight[cacheKey], entry.attemptID == attemptID else {
            return
        }
        inFlight.removeValue(forKey: cacheKey)
        for continuation in entry.waiters.values {
            continuation.resume(returning: data)
        }
    }

    private nonisolated static func fetchAndPersist(
        remoteURL: URL,
        destinationURL: URL?,
        session: URLSession
    ) async -> Data? {
        do {
            var request = URLRequest(url: remoteURL)
            request.timeoutInterval = 15
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled,
                let http = response as? HTTPURLResponse,
                (200...299).contains(http.statusCode),
                let source = CGImageSourceCreateWithData(data as CFData, nil),
                CGImageSourceGetCount(source) > 0,
                CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil
            else {
                return nil
            }
            if let destinationURL {
                try? data.write(
                    to: destinationURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try? LocalMediaFileProtection.apply(to: destinationURL)
            }
            return data
        } catch {
            return nil
        }
    }
}
