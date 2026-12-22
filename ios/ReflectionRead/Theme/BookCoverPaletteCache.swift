import Foundation
import SwiftUI
import Synchronization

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
    }

    private let state = Mutex(State())

    init() {}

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
            let standardizedPath = URL(fileURLWithPath: localPath).standardized.path
            if let attributes = try? FileManager.default.attributesOfItem(atPath: standardizedPath) {
                let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                let mtimeNanoseconds = Self.nanoseconds(from: attributes[.modificationDate] as? Date)
                return "local:\(standardizedPath):\(fileSize):\(mtimeNanoseconds)"
            }
            return "local:\(standardizedPath):missing"
        }
        if let remoteURL {
            return "remote:\(BookCoverFileStore.normalizedRemoteCacheKey(for: remoteURL))"
        }
        return "none"
    }

    func entry(
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme
    ) -> CacheEntry? {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        return state.withLock { $0.entries[key] }
    }

    func store(
        _ palette: AppPalette?,
        bookID: String,
        coverVersionKey: String,
        colorScheme: ColorScheme
    ) {
        let key = CacheKey(bookID: bookID, coverVersionKey: coverVersionKey, isDark: colorScheme == .dark)
        let entry: CacheEntry = palette.map(CacheEntry.resolved) ?? .fallbackToBrand
        state.withLock { state in
            if state.entries[key] == nil {
                state.insertionOrder.append(key)
                while state.insertionOrder.count > Self.maxEntries {
                    let oldestKey = state.insertionOrder.removeFirst()
                    state.entries.removeValue(forKey: oldestKey)
                }
            }
            state.entries[key] = entry
        }
    }

    func invalidate(bookID: String) {
        state.withLock { state in
            state.insertionOrder.removeAll { key in
                guard key.bookID == bookID else { return false }
                state.entries.removeValue(forKey: key)
                return true
            }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.entries.removeAll()
            state.insertionOrder.removeAll()
        }
    }

    private static func nanoseconds(from date: Date?) -> Int64 {
        guard let date else { return 0 }
        let clampedSeconds = min(max(date.timeIntervalSince1970, -9_000_000_000), 9_000_000_000)
        let wholeSeconds = Int64(clampedSeconds.rounded(.towardZero))
        let fractionalNanoseconds = Int64(((clampedSeconds - Double(wholeSeconds)) * 1_000_000_000).rounded())
        return wholeSeconds &* 1_000_000_000 &+ fractionalNanoseconds
    }
}
