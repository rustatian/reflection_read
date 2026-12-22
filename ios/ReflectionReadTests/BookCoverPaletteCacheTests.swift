import Foundation
import SwiftUI
import Testing
import UIKit

@testable import ReflectionRead

@Suite("BookCoverPaletteCache")
struct BookCoverPaletteCacheTests {
    private struct StubProtectionError: Error {}

    struct KeyCase: Sendable, CustomTestStringConvertible {
        let name: String
        let blobID: String?
        let localPath: String?
        let remoteURL: URL?
        let expected: String

        var testDescription: String { name }
    }

    private static let keyCases: [KeyCase] = [
        KeyCase(
            name: "blob ID takes precedence over local path and remote URL",
            blobID: "blob-123",
            localPath: "/tmp/some-cover.jpg",
            remoteURL: URL(string: "https://covers.example.com/book.jpg?sig=abc#frag"),
            expected: "blob:blob-123"
        ),
        KeyCase(
            name: "blob ID is trimmed",
            blobID: "  blob-trimmed  ",
            localPath: nil,
            remoteURL: nil,
            expected: "blob:blob-trimmed"
        ),
        KeyCase(
            name: "whitespace-only blob ID falls back to remote URL without query or fragment",
            blobID: "   ",
            localPath: "",
            remoteURL: URL(string: "https://covers.example.com/book.jpg?sig=rotated#top"),
            expected: "remote:https://covers.example.com/book.jpg"
        ),
        KeyCase(
            name: "missing local path takes precedence over non-nil remote URL",
            blobID: nil,
            localPath: "/tmp/nonexistent-cover.jpg",
            remoteURL: URL(string: "https://covers.example.com/book.jpg"),
            expected: "local:/tmp/nonexistent-cover.jpg:missing"
        ),
        KeyCase(
            name: "all nil returns none",
            blobID: nil,
            localPath: nil,
            remoteURL: nil,
            expected: "none"
        ),
        KeyCase(
            name: "empty strings return none",
            blobID: "",
            localPath: "",
            remoteURL: nil,
            expected: "none"
        ),
    ]

    @Test(arguments: keyCases)
    func coverVersionKeyPrecedenceAndNormalization(testCase: KeyCase) {
        let cache = BookCoverPaletteCache()
        let key = cache.coverVersionKey(
            customCoverBlobID: testCase.blobID,
            localPath: testCase.localPath,
            remoteURL: testCase.remoteURL
        )
        #expect(key == testCase.expected)
    }

    @Test
    func coverVersionKeyStripsRotatingQueryAndFragment() throws {
        let cache = BookCoverPaletteCache()
        let first = try #require(URL(string: "https://storage.example.com/covers/42.jpg?Expires=100&Signature=a#p1"))
        let second = try #require(URL(string: "https://storage.example.com/covers/42.jpg?Expires=200&Signature=b#p2"))

        let firstKey = cache.coverVersionKey(customCoverBlobID: nil, localPath: nil, remoteURL: first)
        let secondKey = cache.coverVersionKey(customCoverBlobID: nil, localPath: nil, remoteURL: second)

        #expect(firstKey == "remote:https://storage.example.com/covers/42.jpg")
        #expect(firstKey == secondKey)
    }

    @Test
    func coverVersionKeyUsesExactTimestampBitsAndSeparatesLoadedSources() throws {
        let cache = BookCoverPaletteCache()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-cache-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appending(path: "cover.jpg")
        let nonStandardizedPath = tempDir.appending(path: "nested/../cover.jpg").path
        let remoteURL = try #require(URL(string: "https://covers.example.com/fallback.jpg?sig=1"))

        let missingKey = cache.coverVersionKey(for: .local(path: nonStandardizedPath))
        #expect(missingKey == "local:\(fileURL.standardized.path):missing")
        #expect(cache.coverVersionKey(for: .inline) == "inline")
        #expect(cache.coverVersionKey(for: .none) == "none")

        let firstData = Data(repeating: 0xAA, count: 128)
        try firstData.write(to: fileURL)
        let firstMtime = Date(timeIntervalSince1970: 1_700_000_000.25)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)
        let firstBits = (firstMtime.timeIntervalSince1970 + 0).bitPattern

        let firstKey = cache.coverVersionKey(
            customCoverBlobID: nil,
            localPath: nonStandardizedPath,
            remoteURL: remoteURL
        )
        #expect(firstKey == "local:\(fileURL.standardized.path):128:\(firstBits)")

        // Remote fallback source keys separately from local or blob sources.
        let remoteKey = cache.coverVersionKey(for: .remote(url: remoteURL))
        let blobFirstKey = cache.coverVersionKey(for: .encryptedBlob(blobID: "blob-1", localPath: fileURL.path))
        #expect(remoteKey == "remote:https://covers.example.com/fallback.jpg")
        #expect(blobFirstKey == "blob:blob-1:128:\(firstBits)")
        #expect(remoteKey != firstKey)
        #expect(remoteKey != blobFirstKey)

        // Overwrite with different content size at same mtime.
        let secondData = Data(repeating: 0xBB, count: 256)
        try secondData.write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)

        let sizeChangedKey = cache.coverVersionKey(for: .local(path: fileURL.path))
        let blobSizeChangedKey = cache.coverVersionKey(for: .encryptedBlob(blobID: "blob-1", localPath: fileURL.path))
        #expect(sizeChangedKey == "local:\(fileURL.standardized.path):256:\(firstBits)")
        #expect(blobSizeChangedKey == "blob:blob-1:256:\(firstBits)")

        // Sub-second mtime change with identical file size produces a new bitPattern key.
        let subSecondMtime = Date(timeIntervalSince1970: 1_700_000_000.5)
        try FileManager.default.setAttributes([.modificationDate: subSecondMtime], ofItemAtPath: fileURL.path)
        let subSecondBits = (subSecondMtime.timeIntervalSince1970 + 0).bitPattern
        let mtimeChangedKey = cache.coverVersionKey(for: .local(path: fileURL.path))
        #expect(mtimeChangedKey == "local:\(fileURL.standardized.path):256:\(subSecondBits)")
        #expect(mtimeChangedKey != sizeChangedKey)
    }

    @Test
    func cacheSeparatesLightAndDarkEntries() {
        let cache = BookCoverPaletteCache()
        let lightPalette = AppPalette.light.applyingCoverAccent(
            BookCoverPaletteExtractor.deriveAccentPalette(
                from: RGBColor(hex: 0x157A79),
                colorScheme: .light,
                canvas: AppPalette.lightCanvasRGB,
                surface: AppPalette.lightSurfaceRGB
            )
        )
        let darkPalette = AppPalette.dark.applyingCoverAccent(
            BookCoverPaletteExtractor.deriveAccentPalette(
                from: RGBColor(hex: 0x157A79),
                colorScheme: .dark,
                canvas: AppPalette.darkCanvasRGB,
                surface: AppPalette.darkSurfaceRGB
            )
        )

        cache.store(lightPalette, bookID: "book-1", coverVersionKey: "blob:v1", colorScheme: .light)
        cache.store(darkPalette, bookID: "book-1", coverVersionKey: "blob:v1", colorScheme: .dark)

        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "blob:v1", colorScheme: .light)
                == .resolved(lightPalette)
        )
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "blob:v1", colorScheme: .dark)
                == .resolved(darkPalette)
        )
        #expect(cache.entry(bookID: "book-1", coverVersionKey: "blob:v2", colorScheme: .light) == nil)
    }

    @Test
    func cacheStoresNilAsFallbackToBrandHit() {
        let cache = BookCoverPaletteCache()
        #expect(cache.entry(bookID: "mono", coverVersionKey: "blob:m1", colorScheme: .light) == nil)

        cache.store(nil, bookID: "mono", coverVersionKey: "blob:m1", colorScheme: .light)

        #expect(cache.entry(bookID: "mono", coverVersionKey: "blob:m1", colorScheme: .light) == .fallbackToBrand)
        #expect(cache.entry(bookID: "mono", coverVersionKey: "blob:m1", colorScheme: .dark) == nil)
    }

    @Test
    func invalidateClearsOnlyMatchingBookAndRemoveAllClearsEverything() {
        let cache = BookCoverPaletteCache()
        cache.store(AppPalette.light, bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .light)
        cache.store(AppPalette.dark, bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .dark)
        cache.store(nil, bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light)
        cache.store(AppPalette.light, bookID: "book-b", coverVersionKey: "blob:b1", colorScheme: .light)

        cache.invalidate(bookID: "book-a")

        #expect(cache.entry(bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .light) == nil)
        #expect(cache.entry(bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .dark) == nil)
        #expect(cache.entry(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light) == nil)
        #expect(
            cache.entry(bookID: "book-b", coverVersionKey: "blob:b1", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        cache.removeAll()
        #expect(cache.entry(bookID: "book-b", coverVersionKey: "blob:b1", colorScheme: .light) == nil)
    }

    @Test
    func storeDropsStaleWriteWhenGenerationChanged() {
        let cache = BookCoverPaletteCache()
        let initial = cache.lookup(bookID: "book-gen", coverVersionKey: "blob:g1", colorScheme: .light)
        #expect(initial.entry == nil)

        cache.invalidate(bookID: "book-gen")
        let acceptedAfterInvalidate = cache.store(
            AppPalette.light,
            bookID: "book-gen",
            coverVersionKey: "blob:g1",
            colorScheme: .light,
            expectedGeneration: initial.generation
        )
        #expect(!acceptedAfterInvalidate)
        #expect(cache.entry(bookID: "book-gen", coverVersionKey: "blob:g1", colorScheme: .light) == nil)

        let fresh = cache.lookup(bookID: "book-gen", coverVersionKey: "blob:g1", colorScheme: .light)
        let acceptedFresh = cache.store(
            AppPalette.light,
            bookID: "book-gen",
            coverVersionKey: "blob:g1",
            colorScheme: .light,
            expectedGeneration: fresh.generation
        )
        #expect(acceptedFresh)
        #expect(
            cache.entry(bookID: "book-gen", coverVersionKey: "blob:g1", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        cache.removeAll()
        let acceptedAfterRemoveAll = cache.store(
            AppPalette.dark,
            bookID: "book-gen",
            coverVersionKey: "blob:g1",
            colorScheme: .light,
            expectedGeneration: fresh.generation
        )
        #expect(!acceptedAfterRemoveAll)
        #expect(cache.entry(bookID: "book-gen", coverVersionKey: "blob:g1", colorScheme: .light) == nil)
    }

    @Test
    func evictionRespectsMaxEntriesInvalidateRemoveAllAndFallbackToBrand() {
        let cache = BookCoverPaletteCache()
        let limit = BookCoverPaletteCache.maxEntries
        #expect(limit == 256)

        for index in 0..<limit {
            cache.store(
                index == 0 ? nil : AppPalette.light,
                bookID: "book-\(index)",
                coverVersionKey: "none",
                colorScheme: .light
            )
        }
        #expect(cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == .fallbackToBrand)

        // Updating an existing entry must not evict another entry or duplicate insertion order.
        cache.store(AppPalette.dark, bookID: "book-0", coverVersionKey: "none", colorScheme: .light)
        #expect(
            cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.dark))
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))

        // Invalidating book-0 and re-inserting it moves it to the back of FIFO order.
        cache.invalidate(bookID: "book-0")
        cache.store(nil, bookID: "book-0", coverVersionKey: "none", colorScheme: .light)
        cache.store(AppPalette.light, bookID: "book-\(limit)", coverVersionKey: "none", colorScheme: .light)
        #expect(cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == nil)
        #expect(cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == .fallbackToBrand)
        #expect(
            cache.entry(bookID: "book-2", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))

        // Invalidating leaves room for one entry without evicting live entries early.
        cache.invalidate(bookID: "book-2")
        cache.store(AppPalette.light, bookID: "book-extra", coverVersionKey: "none", colorScheme: .light)
        #expect(
            cache.entry(bookID: "book-3", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))
        #expect(
            cache.entry(bookID: "book-extra", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        // removeAll resets insertionOrder so refilling to maxEntries retains every inserted entry.
        cache.removeAll()
        for index in 0..<limit {
            cache.store(AppPalette.light, bookID: "refill-\(index)", coverVersionKey: "none", colorScheme: .light)
        }
        #expect(
            cache.entry(bookID: "refill-0", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light)
        )
        #expect(
            cache.entry(bookID: "refill-\(limit - 1)", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )
    }

    @Test
    func concurrentAccessRemainsSafeUnderTaskGroup() async {
        let cache = BookCoverPaletteCache()
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<12 {
                group.addTask {
                    for step in 0..<80 {
                        let bookID = "book-\((worker + step) % 24)"
                        let scheme: ColorScheme = step.isMultiple(of: 2) ? .light : .dark
                        let lookup = cache.lookup(
                            bookID: bookID,
                            coverVersionKey: "remote:\(step % 4)",
                            colorScheme: scheme
                        )
                        cache.store(
                            step.isMultiple(of: 3) ? nil : AppPalette.light,
                            bookID: bookID,
                            coverVersionKey: "remote:\(step % 4)",
                            colorScheme: scheme,
                            expectedGeneration: lookup.generation
                        )
                        if step.isMultiple(of: 11) {
                            cache.invalidate(bookID: bookID)
                        }
                        if worker == 0 && step == 40 {
                            cache.removeAll()
                        }
                    }
                }
            }
        }
        cache.removeAll()
        #expect(cache.entry(bookID: "book-0", coverVersionKey: "remote:0", colorScheme: .light) == nil)
    }

    @Test
    func fileStoreInvalidatesInjectedPaletteCacheOnSaveProtectionFailureAndWipe() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-store-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paletteCache = BookCoverPaletteCache()
        let store = BookCoverFileStore(baseDirectory: tempDir, paletteCache: paletteCache)
        let jpegData = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .systemTeal)

        paletteCache.store(AppPalette.light, bookID: "book-a", coverVersionKey: "blob:a", colorScheme: .light)
        paletteCache.store(AppPalette.dark, bookID: "book-b", coverVersionKey: "blob:b", colorScheme: .dark)

        let savedURL = try store.saveCustomCover(bookID: "book-a", jpegData: jpegData)
        #expect(paletteCache.entry(bookID: "book-a", coverVersionKey: "blob:a", colorScheme: .light) == nil)
        #expect(
            paletteCache.entry(bookID: "book-b", coverVersionKey: "blob:b", colorScheme: .dark)
                == .resolved(AppPalette.dark)
        )

        // Populate memory and palette caches, then fail file protection after write succeeds.
        _ = try #require(await store.loadOrFetchCoverImage(localPath: savedURL.path, remoteURL: nil, maxPixelSize: 162))
        paletteCache.store(AppPalette.light, bookID: "book-a", coverVersionKey: "blob:a", colorScheme: .light)

        let failingStore = BookCoverFileStore(
            baseDirectory: tempDir,
            paletteCache: paletteCache,
            applyFileProtection: { _ in throw StubProtectionError() }
        )
        #expect(throws: StubProtectionError.self) {
            try failingStore.saveCustomCover(bookID: "book-a", jpegData: jpegData)
        }
        #expect(failingStore.cachedCoverImage(localPath: savedURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
        #expect(paletteCache.entry(bookID: "book-a", coverVersionKey: "blob:a", colorScheme: .light) == nil)
        #expect(
            paletteCache.entry(bookID: "book-b", coverVersionKey: "blob:b", colorScheme: .dark)
                == .resolved(AppPalette.dark)
        )

        await store.wipeAllStoredCovers()
        #expect(paletteCache.entry(bookID: "book-b", coverVersionKey: "blob:b", colorScheme: .dark) == nil)
    }

    @Test
    func coverImageLoadReporterDeduplicatesAndReportsKeyImageAndSourceChanges() throws {
        var reporter = CoverImageLoadReporter<String>()
        let firstImage = try #require(UIImage(systemName: "book"))
        let secondImage = try #require(UIImage(systemName: "book.fill"))
        let remoteA = LoadedCoverSource.remote(url: try #require(URL(string: "https://covers.example.com/a.jpg")))
        let localA = LoadedCoverSource.local(path: "/tmp/a.jpg")

        let initialReport = reporter.shouldReport(image: firstImage, source: remoteA, for: "key-1")
        #expect(initialReport)
        let duplicateReport = reporter.shouldReport(image: firstImage, source: remoteA, for: "key-1")
        #expect(!duplicateReport)
        let sourceChangeReport = reporter.shouldReport(image: firstImage, source: localA, for: "key-1")
        #expect(sourceChangeReport)
        let imageChangeReport = reporter.shouldReport(image: secondImage, source: localA, for: "key-1")
        #expect(imageChangeReport)
        let firstNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-1")
        #expect(firstNilReport)
        let duplicateNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-1")
        #expect(!duplicateNilReport)
        let keyChangeNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-2")
        #expect(keyChangeNilReport)
    }
}
