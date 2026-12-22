import CoreGraphics
import Foundation
import SwiftUI
import UIKit

struct LoadedBookCover {
    let bookID: String
    let source: LoadedCoverSource
    let image: UIImage
}

struct ResolvedCoverPaletteState: Equatable {
    let bookID: String
    let source: LoadedCoverSource
    let coverVersionKey: String
    let colorScheme: ColorScheme
    let entry: BookCoverPaletteCache.CacheEntry
}

enum BookCoverPaletteLogic {
    static func isCacheable(source: LoadedCoverSource) -> Bool {
        switch source {
        case .local, .encryptedBlob, .remote:
            true
        case .inline, .none:
            false
        }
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
        extract: @Sendable (CGImage, ColorScheme) -> AppPalette? = BookCoverPaletteExtractor.extractPalette(
            from:colorScheme:
        )
    ) async -> ResolvedCoverPaletteState? {
        guard isCacheable(source: source) else {
            return nil
        }
        let versionKey = cache.coverVersionKey(for: source)
        guard !Task.isCancelled else { return nil }
        if case .local = source, versionKey.hasSuffix(":missing") {
            return nil
        }
        let lookup = cache.lookup(bookID: bookID, coverVersionKey: versionKey, colorScheme: colorScheme)
        if let cached = lookup.entry {
            return ResolvedCoverPaletteState(
                bookID: bookID,
                source: source,
                coverVersionKey: versionKey,
                colorScheme: colorScheme,
                entry: cached
            )
        }
        guard !Task.isCancelled, let cgImage else { return nil }
        let extracted = extract(cgImage, colorScheme)
        guard !Task.isCancelled else { return nil }
        let stored = cache.store(
            extracted,
            bookID: bookID,
            coverVersionKey: versionKey,
            colorScheme: colorScheme,
            expectedGeneration: lookup.generation
        )
        guard stored else { return nil }
        let entry: BookCoverPaletteCache.CacheEntry =
            extracted.map(BookCoverPaletteCache.CacheEntry.resolved) ?? .fallbackToBrand
        return ResolvedCoverPaletteState(
            bookID: bookID,
            source: source,
            coverVersionKey: versionKey,
            colorScheme: colorScheme,
            entry: entry
        )
    }
}

struct BookCoverPaletteModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let bookID: String
    let loadedCover: LoadedBookCover?
    @Binding var resolvedState: ResolvedCoverPaletteState?
    var cache: BookCoverPaletteCache = .shared

    private struct TaskKey: Equatable {
        let bookID: String
        let source: LoadedCoverSource
        let imageID: ObjectIdentifier
        let colorScheme: ColorScheme
    }

    private var taskKey: TaskKey? {
        guard let loadedCover, loadedCover.bookID == bookID else { return nil }
        return TaskKey(
            bookID: bookID,
            source: loadedCover.source,
            imageID: ObjectIdentifier(loadedCover.image),
            colorScheme: colorScheme
        )
    }

    func body(content: Content) -> some View {
        let override = BookCoverPaletteLogic.paletteOverride(
            from: resolvedState,
            bookID: bookID,
            source: loadedCover?.source,
            colorScheme: colorScheme
        )
        content
            .environment(\.bookPaletteOverride, override)
            .task(id: taskKey) {
                guard let taskKey,
                    let loadedCover,
                    loadedCover.bookID == taskKey.bookID,
                    loadedCover.source == taskKey.source,
                    ObjectIdentifier(loadedCover.image) == taskKey.imageID
                else {
                    resolvedState = nil
                    return
                }
                let resolved = await BookCoverPaletteLogic.resolvePalette(
                    bookID: taskKey.bookID,
                    source: taskKey.source,
                    cgImage: loadedCover.image.cgImage,
                    colorScheme: taskKey.colorScheme,
                    cache: cache
                )
                guard !Task.isCancelled else { return }
                resolvedState = resolved
            }
    }
}
