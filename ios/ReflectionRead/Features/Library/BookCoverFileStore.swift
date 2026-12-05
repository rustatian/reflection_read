import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct BookCoverFileStore: Sendable {
    static let maxCoverBytes = 5 * 1024 * 1024
    static let shared = BookCoverFileStore()

    private let customCoversOverride: URL?
    private let remoteCacheOverride: URL?

    init(
        customCoversDirectory: URL? = nil,
        remoteCacheDirectory: URL? = nil
    ) {
        self.customCoversOverride = customCoversDirectory
        self.remoteCacheOverride = remoteCacheDirectory
    }

    init(baseDirectory: URL) {
        self.customCoversOverride = baseDirectory.appending(path: "Covers", directoryHint: .isDirectory)
        self.remoteCacheOverride = baseDirectory.appending(path: "CoverCache", directoryHint: .isDirectory)
    }

    func saveCustomCover(bookID: String, jpegData: Data) throws -> URL {
        let fileURL = try customCoverFileURL(bookID: bookID)
        try jpegData.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try Self.applyProtectedAttributes(to: fileURL)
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
        return fileURL
    }

    func avatarFileURL(userID: String) throws -> URL {
        let directory = try avatarsDirectory()
        return directory.appending(path: "\(userID).jpg")
    }

    func applyProtection(to url: URL) throws {
        try Self.applyProtectedAttributes(to: url)
    }

    func wipeAllStoredCovers() {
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
        remoteURL: URL?
    ) async -> UIImage? {
        if let localPath, !localPath.isEmpty {
            let localURL = URL(fileURLWithPath: localPath)
            if let data = try? Data(contentsOf: localURL), let image = Self.decodeThumbnail(from: data) {
                return image
            }
        }

        guard let remoteURL else { return nil }
        if let cachedURL = cachedFileURL(for: remoteURL),
           let cachedData = try? Data(contentsOf: cachedURL),
           let image = Self.decodeThumbnail(from: cachedData) {
            return image
        }

        do {
            var request = URLRequest(url: remoteURL)
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let image = Self.decodeThumbnail(from: data) else {
                return nil
            }
            if let cachedURL = cachedFileURL(for: remoteURL) {
                try? data.write(to: cachedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try? Self.applyProtectedAttributes(to: cachedURL)
            }
            return image
        } catch {
            return nil
        }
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

    private nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int = 420) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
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
        // Exclude rotating signed URL query parameters so renewed signed GET URLs reuse the same cached cover.
        let cacheKey: String
        if var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            cacheKey = components.string ?? remoteURL.absoluteString
        } else {
            cacheKey = remoteURL.absoluteString
        }
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(name).img")
    }

    private nonisolated static func applyProtectedAttributes(to url: URL) throws {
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
