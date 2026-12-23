import CoreGraphics
import Foundation
import SwiftUI

struct BookCoverRequest: Equatable, Sendable {
    let localPath: String?
    let encryptedBlobID: String?
    let remoteURL: URL?

    init(localPath: String?, encryptedBlobID: String?, remoteURL: URL?) {
        self.localPath = localPath?.isEmpty == true ? nil : localPath
        let trimmedBlobID = encryptedBlobID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.encryptedBlobID = trimmedBlobID?.isEmpty == true ? nil : trimmedBlobID
        self.remoteURL = remoteURL
    }
}

struct LoadedBookCover {
    let bookID: String
    let request: BookCoverRequest
    let source: LoadedCoverSource
    let image: UIImage
    let loadedVersionKey: String?
    let loadedGeneration: BookCoverPaletteCache.GenerationToken?
}

struct ResolvedCoverPaletteState: Equatable {
    let bookID: String
    let source: LoadedCoverSource
    let coverVersionKey: String
    let colorScheme: ColorScheme
    let entry: BookCoverPaletteCache.CacheEntry
}

enum PaletteResolutionOutcome: Equatable {
    case resolved(ResolvedCoverPaletteState)
    case staleCoverNeedsReload
    case unavailable
}

enum BookCoverPaletteLogic {
    struct TaskKey: Equatable {
        let bookID: String
        let source: LoadedCoverSource
        let imageID: ObjectIdentifier
        let colorScheme: ColorScheme
        let loadedVersionKey: String?
        let loadedGeneration: BookCoverPaletteCache.GenerationToken?
    }

    static func taskKey(
        bookID: String,
        loadedCover: LoadedBookCover?,
        colorScheme: ColorScheme
    ) -> TaskKey? {
        guard let loadedCover, loadedCover.bookID == bookID else { return nil }
        return TaskKey(
            bookID: bookID,
            source: loadedCover.source,
            imageID: ObjectIdentifier(loadedCover.image),
            colorScheme: colorScheme,
            loadedVersionKey: loadedCover.loadedVersionKey,
            loadedGeneration: loadedCover.loadedGeneration
        )
    }

    static func activeCover(
        _ cover: LoadedBookCover?,
        bookID: String,
        request: BookCoverRequest
    ) -> LoadedBookCover? {
        guard let cover, cover.bookID == bookID, cover.request == request else {
            return nil
        }
        return cover
    }

    static func paletteOverride(
        from state: ResolvedCoverPaletteState?,
        bookID: String,
        source: LoadedCoverSource?,
        colorScheme: ColorScheme
    ) -> AppPalette? {
        guard let state,
            let source,
            state.bookID == bookID,
            state.source == source,
            state.colorScheme == colorScheme,
            case let .resolved(palette) = state.entry
        else {
            return nil
        }
        return palette
    }

    @concurrent
    static func resolvePalette(
        bookID: String,
        source: LoadedCoverSource,
        cgImage: CGImage?,
        colorScheme: ColorScheme,
        cache: BookCoverPaletteCache,
        loadedVersionKey: String? = nil,
        expectedGeneration: BookCoverPaletteCache.GenerationToken? = nil,
        extract: @Sendable (CGImage, ColorScheme) -> AppPalette? = BookCoverPaletteExtractor.extractPalette(
            from:colorScheme:
        )
    ) async -> PaletteResolutionOutcome {
        let currentVersionKey: String
        switch source {
        case let .local(path), let .encryptedBlob(_, path):
            guard !path.isEmpty, let fileStamp = BookCoverPaletteCache.localFileStamp(forPath: path) else {
                return .unavailable
            }
            currentVersionKey = BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: fileStamp)
            guard !Task.isCancelled else { return .unavailable }
            if loadedVersionKey != currentVersionKey {
                return .staleCoverNeedsReload
            }
        case .remote:
            currentVersionKey = BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: nil)
            guard !Task.isCancelled else { return .unavailable }
            if let loadedVersionKey, loadedVersionKey != currentVersionKey {
                return .staleCoverNeedsReload
            }
        case .inline, .none:
            return .unavailable
        }
        let lookup = cache.lookup(bookID: bookID, coverVersionKey: currentVersionKey, colorScheme: colorScheme)
        if let expectedGeneration, lookup.generation != expectedGeneration {
            return .staleCoverNeedsReload
        }
        if let cached = lookup.entry {
            return .resolved(
                ResolvedCoverPaletteState(
                    bookID: bookID,
                    source: source,
                    coverVersionKey: currentVersionKey,
                    colorScheme: colorScheme,
                    entry: cached
                )
            )
        }
        guard !Task.isCancelled, let cgImage else { return .unavailable }
        let extracted = extract(cgImage, colorScheme)
        guard !Task.isCancelled else { return .unavailable }
        switch source {
        case let .local(path), let .encryptedBlob(_, path):
            guard let latestStamp = BookCoverPaletteCache.localFileStamp(forPath: path) else {
                return .unavailable
            }
            if BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: latestStamp) != currentVersionKey {
                return .staleCoverNeedsReload
            }
        case .remote, .inline, .none:
            break
        }
        let stored = cache.store(
            extracted,
            bookID: bookID,
            coverVersionKey: currentVersionKey,
            colorScheme: colorScheme,
            expectedGeneration: expectedGeneration ?? lookup.generation
        )
        guard stored else { return .staleCoverNeedsReload }
        let entry: BookCoverPaletteCache.CacheEntry =
            extracted.map(BookCoverPaletteCache.CacheEntry.resolved) ?? .fallbackToBrand
        return .resolved(
            ResolvedCoverPaletteState(
                bookID: bookID,
                source: source,
                coverVersionKey: currentVersionKey,
                colorScheme: colorScheme,
                entry: entry
            )
        )
    }
}

struct BookCoverPaletteModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let bookID: String
    let loadedCover: LoadedBookCover?
    @Binding var resolvedState: ResolvedCoverPaletteState?
    var cache: BookCoverPaletteCache = .shared
    var onPaletteResolved: (() -> Void)? = nil
    var onStaleCoverDetected: ((LoadedBookCover) -> Void)? = nil

    func body(content: Content) -> some View {
        let taskKey = BookCoverPaletteLogic.taskKey(
            bookID: bookID,
            loadedCover: loadedCover,
            colorScheme: colorScheme
        )
        let override = BookCoverPaletteLogic.paletteOverride(
            from: resolvedState,
            bookID: bookID,
            source: loadedCover?.source,
            colorScheme: colorScheme
        )
        content
            .environment(\.bookPaletteOverride, override)
            .task(id: taskKey) {
                guard let taskKey, let loadedCover else {
                    resolvedState = nil
                    return
                }
                let outcome = await BookCoverPaletteLogic.resolvePalette(
                    bookID: taskKey.bookID,
                    source: taskKey.source,
                    cgImage: loadedCover.image.cgImage,
                    colorScheme: taskKey.colorScheme,
                    cache: cache,
                    loadedVersionKey: loadedCover.loadedVersionKey,
                    expectedGeneration: loadedCover.loadedGeneration
                )
                guard !Task.isCancelled else { return }
                switch outcome {
                case let .resolved(state):
                    resolvedState = state
                    onPaletteResolved?()
                case .staleCoverNeedsReload:
                    resolvedState = nil
                    onStaleCoverDetected?(loadedCover)
                case .unavailable:
                    resolvedState = nil
                }
            }
    }
}
