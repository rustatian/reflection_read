import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UIKit
import UniformTypeIdentifiers

struct BookCoverFileStore: Sendable {
    static let maxCoverBytes = 5 * 1024 * 1024
    static let shared = BookCoverFileStore()

    private let customCoversOverride: URL?
    private let remoteCacheOverride: URL?
    private let urlSession: URLSession
    private let memoryCache = CoverImageMemoryCache()
    private let remoteDownloadCoordinator = RemoteCoverDownloadCoordinator()

    init(
        customCoversDirectory: URL? = nil,
        remoteCacheDirectory: URL? = nil,
        urlSession: URLSession = .shared
    ) {
        self.customCoversOverride = customCoversDirectory
        self.remoteCacheOverride = remoteCacheDirectory
        self.urlSession = urlSession
    }

    init(baseDirectory: URL, urlSession: URLSession = .shared) {
        self.customCoversOverride = baseDirectory.appending(path: "Covers", directoryHint: .isDirectory)
        self.remoteCacheOverride = baseDirectory.appending(path: "CoverCache", directoryHint: .isDirectory)
        self.urlSession = urlSession
    }

    func saveCustomCover(bookID: String, jpegData: Data) throws -> URL {
        let fileURL = try customCoverFileURL(bookID: bookID)
        try jpegData.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try Self.applyProtectedAttributes(to: fileURL)
        invalidateCache(forLocalPath: fileURL.path)
        return fileURL
    }

    func customCoverFileURL(bookID: String) throws -> URL {
        let directory = try customCoversDirectory()
        return directory.appending(path: "\(bookID).jpg")
    }

    func saveAvatar(userID: String, jpegData: Data) throws -> URL {
        let fileURL = try avatarFileURL(userID: userID)
        try jpegData.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try Self.applyProtectedAttributes(to: fileURL)
        invalidateCache(forLocalPath: fileURL.path)
        return fileURL
    }

    func avatarFileURL(userID: String) throws -> URL {
        let directory = try avatarsDirectory()
        return directory.appending(path: "\(userID).jpg")
    }

    func applyProtection(to url: URL) throws {
        try Self.applyProtectedAttributes(to: url)
    }

    nonisolated func wipeAllStoredCovers() {
        let fileManager = FileManager.default
        if let customDir = try? customCoversDirectory() {
            try? fileManager.removeItem(at: customDir)
        }
        if let cacheDir = try? remoteCacheDirectory() {
            try? fileManager.removeItem(at: cacheDir)
        }
        if let avatarDir = try? avatarsDirectory() {
            try? fileManager.removeItem(at: avatarDir)
        }
        memoryCache.removeAll()
    }

    nonisolated func cachedCoverImage(
        localPath: String?,
        remoteURL: URL?,
        maxPixelSize: Int = 420
    ) -> UIImage? {
        let boundedPixelSize = max(1, maxPixelSize)
        if let localPath, !localPath.isEmpty {
            let sourceKey = Self.localSourceKey(forPath: localPath)
            if let image = memoryCache.image(forSourceKey: sourceKey, maxPixelSize: boundedPixelSize) {
                return image
            }
        }
        if let remoteURL {
            let sourceKey = Self.remoteSourceKey(for: remoteURL)
            if let image = memoryCache.image(forSourceKey: sourceKey, maxPixelSize: boundedPixelSize) {
                return image
            }
        }
        return nil
    }

    nonisolated func invalidateCache(forLocalPath path: String) {
        guard !path.isEmpty else { return }
        memoryCache.removeImages(forSourceKey: Self.localSourceKey(forPath: path))
    }

    nonisolated func localFileExists(atPath path: String?) async -> Bool {
        guard let path, !path.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    nonisolated static func normalizeCoverJPEG(
        from data: Data,
        maxDimension: CGFloat = 800,
        compressionQuality: CGFloat = 0.82
    ) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality,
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
        maxPixelSize: Int = 420
    ) async -> UIImage? {
        let boundedPixelSize = max(1, maxPixelSize)

        if let localPath, !localPath.isEmpty {
            let localKey = Self.localSourceKey(forPath: localPath)
            if let cached = memoryCache.image(forSourceKey: localKey, maxPixelSize: boundedPixelSize) {
                return cached
            }
            let localURL = URL(fileURLWithPath: localPath)
            if let image = Self.decodeThumbnail(at: localURL, maxPixelSize: boundedPixelSize) {
                memoryCache.insert(image, forSourceKey: localKey, maxPixelSize: boundedPixelSize)
                return image
            }
        }

        guard !Task.isCancelled, let remoteURL else { return nil }
        let remoteKey = Self.remoteSourceKey(for: remoteURL)
        if let cached = memoryCache.image(forSourceKey: remoteKey, maxPixelSize: boundedPixelSize) {
            return cached
        }

        let cachedURL = cachedFileURL(for: remoteURL)
        if let cachedURL,
           let image = Self.decodeThumbnail(at: cachedURL, maxPixelSize: boundedPixelSize) {
            memoryCache.insert(image, forSourceKey: remoteKey, maxPixelSize: boundedPixelSize)
            return image
        }

        guard !Task.isCancelled else { return nil }
        guard let data = await remoteDownloadCoordinator.download(
            remoteURL: remoteURL,
            cacheKey: remoteKey,
            destinationURL: cachedURL,
            session: urlSession
        ) else {
            return nil
        }

        guard !Task.isCancelled else { return nil }
        if let cached = memoryCache.image(forSourceKey: remoteKey, maxPixelSize: boundedPixelSize) {
            return cached
        }
        guard let image = Self.decodeThumbnail(from: data, maxPixelSize: boundedPixelSize) else {
            return nil
        }
        memoryCache.insert(image, forSourceKey: remoteKey, maxPixelSize: boundedPixelSize)
        return image
    }

    nonisolated static func normalizedISBN(from raw: String) -> String? {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace && $0 != "-" }
            .uppercased()

        let isASCIIDigit: (Character) -> Bool = { char in
            guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else { return false }
            return scalar.value >= 0x30 && scalar.value <= 0x39
        }

        if stripped.count == 13, (stripped.hasPrefix("978") || stripped.hasPrefix("979")), stripped.allSatisfy(isASCIIDigit) {
            return stripped
        }
        if stripped.count == 10 {
            let prefix = stripped.dropLast()
            guard prefix.allSatisfy(isASCIIDigit), let last = stripped.last, isASCIIDigit(last) || last == "X" else {
                return nil
            }
            return stripped
        }
        return nil
    }

    nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int = 420) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decodeThumbnail(at fileURL: URL, maxPixelSize: Int) -> UIImage? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func createThumbnail(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let boundedPixelSize = max(1, maxPixelSize)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private nonisolated static func localSourceKey(forPath path: String) -> String {
        let normalizedPath = URL(fileURLWithPath: path).standardized.path
        return "local:\(normalizedPath)"
    }

    private nonisolated static func remoteSourceKey(for remoteURL: URL) -> String {
        "remote:\(normalizedRemoteCacheKey(for: remoteURL))"
    }

    private nonisolated static func normalizedRemoteCacheKey(for remoteURL: URL) -> String {
        // Exclude rotating signed URL query parameters so renewed signed GET URLs reuse the same cached cover.
        if var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            return components.string ?? remoteURL.absoluteString
        }
        return remoteURL.absoluteString
    }

    private nonisolated func customCoversDirectory() throws -> URL {
        let directory: URL
        if let customCoversOverride {
            directory = customCoversOverride
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            directory = base.appending(path: "ReflectionRead/Covers", directoryHint: .isDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private nonisolated func avatarsDirectory() throws -> URL {
        let directory: URL
        if let customCoversOverride {
            directory = customCoversOverride.deletingLastPathComponent().appending(path: "Avatars", directoryHint: .isDirectory)
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            directory = base.appending(path: "ReflectionRead/Avatars", directoryHint: .isDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private nonisolated func remoteCacheDirectory() throws -> URL {
        let directory: URL
        if let remoteCacheOverride {
            directory = remoteCacheOverride
        } else {
            let base = try FileManager.default.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            directory = base.appending(path: "ReflectionRead/CoverCache", directoryHint: .isDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private nonisolated func cachedFileURL(for remoteURL: URL) -> URL? {
        guard let directory = try? remoteCacheDirectory() else { return nil }
        let cacheKey = Self.normalizedRemoteCacheKey(for: remoteURL)
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(name).img")
    }

    fileprivate nonisolated static func applyProtectedAttributes(to url: URL) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }
}

private final class CoverImageMemoryCache: @unchecked Sendable {
    private struct State: Sendable {
        var keysBySource: [String: Set<String>] = [:]
        var sourceInsertionOrder: [String] = []
    }

    private static let maxTrackedSources = 512

    private let cache: NSCache<NSString, UIImage>
    private let state = Mutex(State())

    init() {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 48 * 1024 * 1024
        self.cache = cache
    }

    func image(forSourceKey sourceKey: String, maxPixelSize: Int) -> UIImage? {
        let key = Self.cacheKey(sourceKey: sourceKey, maxPixelSize: maxPixelSize) as NSString
        return state.withLock { _ in
            cache.object(forKey: key)
        }
    }

    func insert(_ image: UIImage, forSourceKey sourceKey: String, maxPixelSize: Int) {
        let key = Self.cacheKey(sourceKey: sourceKey, maxPixelSize: maxPixelSize)
        let cost = Self.decodedByteCost(for: image)
        state.withLock { state in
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
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }
    }

    func removeImages(forSourceKey sourceKey: String) {
        state.withLock { state in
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
                  CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else {
                return nil
            }
            if let destinationURL {
                try? data.write(to: destinationURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try? BookCoverFileStore.applyProtectedAttributes(to: destinationURL)
            }
            return data
        } catch {
            return nil
        }
    }
}
