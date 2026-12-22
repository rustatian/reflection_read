import Foundation
import SwiftUI
import Synchronization

enum LoadedCoverSource: Sendable, Equatable {
    case local(path: String)
    case encryptedBlob(blobID: String, localPath: String)
    case remote(url: URL)
    case inline
    case none
}

final class BookCoverPaletteCache: Sendable {
    static let shared = BookCoverPaletteCache()
    static let maxEntries = 256

    enum CacheEntry: Sendable, Equatable {
        case resolved(AppPalette)
        case fallbackToBrand
    }

    private struct CacheKey: Hashable, Sendable {
        let bookID: String
        let coverVersionKey: String
        let isDark: Bool
    }

    private struct State: Sendable {
        var entries: [CacheKey: CacheEntry] = [:]
        var insertionOrder: [CacheKey] = []
        var generation: UInt64 = 0
    }

    private let state = Mutex(State())

    init() {}

    func coverVersionKey(for source: LoadedCoverSource) -> String {
        switch source {
        case let .encryptedBlob(blobID, localPath):
            let trimmed = blobID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let stamp = Self.localFileStamp(forPath: localPath) {
                    return "blob:\(trimmed):\(stamp)"
                }
                return "blob:\(trimmed)"
            }
            return Self.localVersionKey(forPath: localPath)
        case let .local(path):
            return Self.localVersionKey(forPath: path)
        case let .remote(url):
            return "remote:\(BookCoverFileStore.normalizedRemoteCacheKey(for: url))"
        case .inline:
            return "inline"
        case .none:
            return "none"
        }
    }

    func coverVersionKey(
        customCoverBlobID: String?,
        localPath: String?,
        remoteURL: URL?
    ) -> String {
        if let blobID = customCoverBlobID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !blobID.isEmpty
        {
            return "blob:\(blobID)"
        }
        if let localPath, !localPath.isEmpty {
            return Self.localVersionKey(forPath: localPath)
        }
        if let remoteURL {
            return coverVersionKey(for: .remote(url: remoteURL))
        }
        return "none"
    }

    func lookup(
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme
    ) -> (entry: CacheEntry?, generation: UInt64) {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        return state.withLock { state in
            (state.entries[key], state.generation)
        }
    }

    func entry(
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme
    ) -> CacheEntry? {
        lookup(bookID: bookID, coverVersionKey: coverVersionKey, colorScheme: colorScheme).entry
    }

    @discardableResult
    func store(
        _ palette: AppPalette?,
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        let entry: CacheEntry = palette.map(CacheEntry.resolved) ?? .fallbackToBrand
        return state.withLock { state in
            if let expectedGeneration, expectedGeneration != state.generation {
                return false
            }
            if state.entries[key] == nil {
                state.insertionOrder.append(key)
                while state.insertionOrder.count > Self.maxEntries {
                    let oldestKey = state.insertionOrder.removeFirst()
                    state.entries.removeValue(forKey: oldestKey)
                }
            }
            state.entries[key] = entry
            return true
        }
    }

    func invalidate(bookID: String) {
        state.withLock { state in
            state.generation &+= 1
            state.insertionOrder.removeAll { key in
                guard key.bookID == bookID else { return false }
                state.entries.removeValue(forKey: key)
                return true
            }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.generation &+= 1
            state.entries.removeAll()
            state.insertionOrder.removeAll()
        }
    }

    private static func localVersionKey(forPath localPath: String) -> String {
        guard !localPath.isEmpty else { return "none" }
        let standardizedPath = URL(fileURLWithPath: localPath).standardized.path
        if let stamp = localFileStamp(forPath: standardizedPath) {
            return "local:\(standardizedPath):\(stamp)"
        }
        return "local:\(standardizedPath):missing"
    }

    private static func localFileStamp(forPath path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let standardizedPath = URL(fileURLWithPath: path).standardized.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: standardizedPath) else {
            return nil
        }
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let mtimeBits = (mtime + 0).bitPattern
        return "\(fileSize):\(mtimeBits)"
    }
}
