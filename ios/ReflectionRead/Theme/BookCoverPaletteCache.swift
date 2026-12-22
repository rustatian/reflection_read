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
    static let maxTrackedBookGenerations = 1024

    struct GenerationToken: Sendable, Equatable {
        let wipe: UInt64
        let book: UInt64
    }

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
        var wipeGeneration: UInt64 = 0
        var bookGenerations: [String: UInt64] = [:]
    }

    private let state = Mutex(State())

    init() {}

    static func coverVersionKey(for source: LoadedCoverSource, fileStamp: String?) -> String {
        switch source {
        case let .encryptedBlob(blobID, localPath):
            let trimmed = blobID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let fileStamp {
                    return "blob:\(trimmed):\(fileStamp)"
                }
                return "blob:\(trimmed)"
            }
            return Self.localVersionKey(forPath: localPath, fileStamp: fileStamp)
        case let .local(path):
            return Self.localVersionKey(forPath: path, fileStamp: fileStamp)
        case let .remote(url):
            return "remote:\(BookCoverFileStore.normalizedRemoteCacheKey(for: url))"
        case .inline:
            return "inline"
        case .none:
            return "none"
        }
    }

    func coverVersionKey(for source: LoadedCoverSource) -> String {
        switch source {
        case let .encryptedBlob(_, localPath):
            Self.coverVersionKey(for: source, fileStamp: Self.localFileStamp(forPath: localPath))
        case let .local(path):
            Self.coverVersionKey(for: source, fileStamp: Self.localFileStamp(forPath: path))
        case .remote, .inline, .none:
            Self.coverVersionKey(for: source, fileStamp: nil)
        }
    }

    func generationToken(forBookID bookID: String) -> GenerationToken {
        state.withLock { state in
            GenerationToken(wipe: state.wipeGeneration, book: state.bookGenerations[bookID, default: 0])
        }
    }

    func lookup(
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme
    ) -> (entry: CacheEntry?, generation: GenerationToken) {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        return state.withLock { state in
            let token = GenerationToken(wipe: state.wipeGeneration, book: state.bookGenerations[bookID, default: 0])
            return (state.entries[key], token)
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
        expectedGeneration: GenerationToken? = nil
    ) -> Bool {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        let entry: CacheEntry = palette.map(CacheEntry.resolved) ?? .fallbackToBrand
        return state.withLock { state in
            let current = GenerationToken(wipe: state.wipeGeneration, book: state.bookGenerations[bookID, default: 0])
            if let expectedGeneration, expectedGeneration != current {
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
            if state.bookGenerations[bookID] == nil, state.bookGenerations.count >= Self.maxTrackedBookGenerations {
                state.wipeGeneration &+= 1
                state.bookGenerations.removeAll()
            }
            state.bookGenerations[bookID, default: 0] &+= 1
            state.insertionOrder.removeAll { key in
                guard key.bookID == bookID else { return false }
                state.entries.removeValue(forKey: key)
                return true
            }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.wipeGeneration &+= 1
            state.bookGenerations.removeAll()
            state.entries.removeAll()
            state.insertionOrder.removeAll()
        }
    }

    private static func localVersionKey(forPath localPath: String, fileStamp: String?) -> String {
        guard !localPath.isEmpty else { return "none" }
        let standardizedPath = URL(fileURLWithPath: localPath).standardized.path
        if let fileStamp {
            return "local:\(standardizedPath):\(fileStamp)"
        }
        return "local:\(standardizedPath):missing"
    }

    static func localFileStamp(forPath path: String) -> String? {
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
