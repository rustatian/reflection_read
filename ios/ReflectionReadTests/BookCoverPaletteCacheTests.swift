import Foundation
import SwiftUI
import Testing

@testable import ReflectionRead

@Suite("BookCoverPaletteCache")
struct BookCoverPaletteCacheTests {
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
    func coverVersionKeyChangesWhenLocalFileChangesAndMarksMissingFiles() throws {
        let cache = BookCoverPaletteCache()
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-cache-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appending(path: "cover.jpg")
        let nonStandardizedPath =
            tempDir
            .appending(path: "nested/../cover.jpg")
            .path

        let missingKey = cache.coverVersionKey(
            customCoverBlobID: nil,
            localPath: nonStandardizedPath,
            remoteURL: nil
        )
        #expect(missingKey == "local:\(fileURL.standardized.path):missing")

        let firstData = Data(repeating: 0xAA, count: 128)
        try firstData.write(to: fileURL)
        let firstMtime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)

        let firstKey = cache.coverVersionKey(
            customCoverBlobID: nil,
            localPath: nonStandardizedPath,
            remoteURL: nil
        )
        #expect(firstKey.hasPrefix("local:\(fileURL.standardized.path):128:"))
        #expect(firstKey != missingKey)

        // Overwrite with different content size at same mtime.
        let secondData = Data(repeating: 0xBB, count: 256)
        try secondData.write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)

        let sizeChangedKey = cache.coverVersionKey(
            customCoverBlobID: nil,
            localPath: fileURL.path,
            remoteURL: nil
        )
        #expect(sizeChangedKey.hasPrefix("local:\(fileURL.standardized.path):256:"))
        #expect(sizeChangedKey != firstKey)

        // Keep exact same size but change mtime.
        let secondMtime = Date(timeIntervalSince1970: 1_700_000_005)
        try FileManager.default.setAttributes([.modificationDate: secondMtime], ofItemAtPath: fileURL.path)

        let mtimeChangedKey = cache.coverVersionKey(
            customCoverBlobID: nil,
            localPath: fileURL.path,
            remoteURL: nil
        )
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
    func evictionRespectsMaxEntriesAndEvictsOldestInsertedEntry() {
        let cache = BookCoverPaletteCache()
        let limit = BookCoverPaletteCache.maxEntries
        #expect(limit == 256)

        for index in 0..<limit {
            cache.store(
                AppPalette.light,
                bookID: "book-\(index)",
                coverVersionKey: "none",
                colorScheme: .light
            )
        }

        // Updating an existing entry must not evict another entry or duplicate insertion order.
        cache.store(
            AppPalette.dark,
            bookID: "book-0",
            coverVersionKey: "none",
            colorScheme: .light
        )
        #expect(
            cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.dark))
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))

        // Inserting one entry past maxEntries evicts book-0 (oldest inserted).
        cache.store(
            AppPalette.light,
            bookID: "book-\(limit)",
            coverVersionKey: "none",
            colorScheme: .light
        )
        #expect(cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == nil)
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))
        #expect(
            cache.entry(bookID: "book-\(limit)", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        // Inserting one more evicts book-1.
        cache.store(
            AppPalette.light,
            bookID: "book-\(limit + 1)",
            coverVersionKey: "none",
            colorScheme: .light
        )
        #expect(cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == nil)
        #expect(
            cache.entry(bookID: "book-2", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light))
    }
}
