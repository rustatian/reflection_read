import Foundation
import SwiftUI
import Testing

@testable import ReflectionRead

@Suite("BookCoverPaletteCache")
struct BookCoverPaletteCacheTests {
    private struct StubProtectionError: Error {}

    @Test
    func coverVersionKeyHandlesLoadedCoverSources() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-cache-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appending(path: "cover.jpg")
        let nonStandardizedPath = tempDir.appending(path: "nested/../cover.jpg").path
        let remoteFirst = try #require(
            URL(string: "https://storage.example.com/covers/42.jpg?Expires=100&Signature=a#p1")
        )
        let remoteSecond = try #require(
            URL(string: "https://storage.example.com/covers/42.jpg?Expires=200&Signature=b#p2")
        )

        #expect(Self.versionKey(for: .inline) == "inline")
        #expect(Self.versionKey(for: .none) == "none")
        #expect(Self.versionKey(for: .local(path: "")) == "none")
        #expect(
            Self.versionKey(for: .local(path: nonStandardizedPath))
                == "local:\(fileURL.standardized.path):missing")
        #expect(
            Self.versionKey(for: .encryptedBlob(blobID: "  blob-trimmed  ", localPath: nonStandardizedPath))
                == "blob:blob-trimmed"
        )
        #expect(
            Self.versionKey(for: .encryptedBlob(blobID: "   ", localPath: nonStandardizedPath))
                == "local:\(fileURL.standardized.path):missing"
        )
        #expect(Self.versionKey(for: .encryptedBlob(blobID: "   ", localPath: "")) == "none")

        let remoteFirstKey = Self.versionKey(for: .remote(url: remoteFirst))
        let remoteSecondKey = Self.versionKey(for: .remote(url: remoteSecond))
        #expect(remoteFirstKey == "remote:https://storage.example.com/covers/42.jpg")
        #expect(remoteFirstKey == remoteSecondKey)

        let firstData = Data(repeating: 0xAA, count: 128)
        try firstData.write(to: fileURL)
        let firstMtime = Date(timeIntervalSince1970: 1_700_000_000.25)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)
        let firstBits = (firstMtime.timeIntervalSince1970 + 0).bitPattern

        let localFirstKey = Self.versionKey(for: .local(path: nonStandardizedPath))
        let blobFirstKey = Self.versionKey(for: .encryptedBlob(blobID: "  blob-1  ", localPath: fileURL.path))
        let blankBlobExistingFileKey = Self.versionKey(
            for: .encryptedBlob(blobID: "   ", localPath: nonStandardizedPath)
        )
        #expect(localFirstKey == "local:\(fileURL.standardized.path):128:\(firstBits)")
        #expect(blobFirstKey == "blob:blob-1:128:\(firstBits)")
        #expect(blankBlobExistingFileKey == localFirstKey)
        #expect(remoteFirstKey != localFirstKey)
        #expect(remoteFirstKey != blobFirstKey)

        // Overwrite with different content size at same mtime.
        let secondData = Data(repeating: 0xBB, count: 256)
        try secondData.write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: firstMtime], ofItemAtPath: fileURL.path)

        let sizeChangedKey = Self.versionKey(for: .local(path: fileURL.path))
        let blobSizeChangedKey = Self.versionKey(for: .encryptedBlob(blobID: "blob-1", localPath: fileURL.path))
        #expect(sizeChangedKey == "local:\(fileURL.standardized.path):256:\(firstBits)")
        #expect(blobSizeChangedKey == "blob:blob-1:256:\(firstBits)")

        // Sub-second mtime change with identical file size produces a new bitPattern key.
        let subSecondMtime = Date(timeIntervalSince1970: 1_700_000_000.5)
        try FileManager.default.setAttributes([.modificationDate: subSecondMtime], ofItemAtPath: fileURL.path)
        let subSecondBits = (subSecondMtime.timeIntervalSince1970 + 0).bitPattern
        let mtimeChangedKey = Self.versionKey(for: .local(path: fileURL.path))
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
                surface: AppPalette.lightSurfaceRGB,
                surfaceSecondary: AppPalette.lightSurfaceSecondaryRGB,
                reflectionStay: AppPalette.lightReflectionStayRGB
            )
        )
        let darkPalette = AppPalette.dark.applyingCoverAccent(
            BookCoverPaletteExtractor.deriveAccentPalette(
                from: RGBColor(hex: 0x157A79),
                colorScheme: .dark,
                canvas: AppPalette.darkCanvasRGB,
                surface: AppPalette.darkSurfaceRGB,
                surfaceSecondary: AppPalette.darkSurfaceSecondaryRGB,
                reflectionStay: AppPalette.darkReflectionStayRGB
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
    func storeScopesGenerationTokenPerBookAndWipe() {
        let cache = BookCoverPaletteCache()
        let bookAInitial = cache.lookup(bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .light)
        #expect(bookAInitial.entry == nil)

        // Invalidating book-b must not reject an in-flight write for book-a.
        cache.invalidate(bookID: "book-b")
        let acceptedAfterOtherBookInvalidate = cache.store(
            AppPalette.light,
            bookID: "book-a",
            coverVersionKey: "blob:a1",
            colorScheme: .light,
            expectedGeneration: bookAInitial.generation
        )
        #expect(acceptedAfterOtherBookInvalidate)
        #expect(
            cache.entry(bookID: "book-a", coverVersionKey: "blob:a1", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        // Invalidating book-a rejects a stale write carrying the pre-invalidation token.
        let bookAInFlight = cache.lookup(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light)
        cache.invalidate(bookID: "book-a")
        let acceptedAfterSameBookInvalidate = cache.store(
            AppPalette.dark,
            bookID: "book-a",
            coverVersionKey: "blob:a2",
            colorScheme: .light,
            expectedGeneration: bookAInFlight.generation
        )
        #expect(acceptedAfterSameBookInvalidate == false)
        #expect(cache.entry(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light) == nil)

        let fresh = cache.lookup(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light)
        let acceptedFresh = cache.store(
            AppPalette.light,
            bookID: "book-a",
            coverVersionKey: "blob:a2",
            colorScheme: .light,
            expectedGeneration: fresh.generation
        )
        #expect(acceptedFresh)
        #expect(
            cache.entry(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light)
                == .resolved(AppPalette.light)
        )

        // removeAll invalidates every book token.
        cache.removeAll()
        let acceptedAfterRemoveAll = cache.store(
            AppPalette.dark,
            bookID: "book-a",
            coverVersionKey: "blob:a2",
            colorScheme: .light,
            expectedGeneration: fresh.generation
        )
        #expect(acceptedAfterRemoveAll == false)
        #expect(cache.entry(bookID: "book-a", coverVersionKey: "blob:a2", colorScheme: .light) == nil)
    }

    @Test
    func invalidateRolloverAtMaxTrackedBookGenerationsInvalidatesOlderTokens() {
        let cache = BookCoverPaletteCache()
        let kept = cache.lookup(bookID: "book-keep", coverVersionKey: "blob:k1", colorScheme: .light)

        for index in 0..<BookCoverPaletteCache.maxTrackedBookGenerations {
            cache.invalidate(bookID: "book-other-\(index)")
        }
        let acceptedAtLimit = cache.store(
            AppPalette.light,
            bookID: "book-keep",
            coverVersionKey: "blob:k1",
            colorScheme: .light,
            expectedGeneration: kept.generation
        )
        #expect(acceptedAtLimit)

        // Invalidating one more distinct book triggers wipeGeneration rollover.
        cache.invalidate(bookID: "book-overflow")
        let acceptedAfterRollover = cache.store(
            AppPalette.dark,
            bookID: "book-keep",
            coverVersionKey: "blob:k2",
            colorScheme: .light,
            expectedGeneration: kept.generation
        )
        #expect(acceptedAfterRollover == false)
        #expect(cache.entry(bookID: "book-keep", coverVersionKey: "blob:k2", colorScheme: .light) == nil)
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

        // Evicting a full queue removes a fallbackToBrand entry at the front while keeping the next resolved entry.
        cache.store(AppPalette.dark, bookID: "book-evict-fallback", coverVersionKey: "none", colorScheme: .light)
        #expect(cache.entry(bookID: "book-0", coverVersionKey: "none", colorScheme: .light) == nil)
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )
        #expect(
            cache.entry(bookID: "book-evict-fallback", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.dark)
        )

        // Updating an existing entry must not evict another entry or duplicate insertion order.
        cache.store(AppPalette.dark, bookID: "book-1", coverVersionKey: "none", colorScheme: .light)
        #expect(
            cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.dark)
        )
        #expect(
            cache.entry(bookID: "book-2", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light)
        )

        // Invalidating book-1 and re-inserting it moves it to the back of FIFO order.
        cache.invalidate(bookID: "book-1")
        cache.store(nil, bookID: "book-1", coverVersionKey: "none", colorScheme: .light)
        cache.store(AppPalette.light, bookID: "book-\(limit)", coverVersionKey: "none", colorScheme: .light)
        #expect(cache.entry(bookID: "book-2", coverVersionKey: "none", colorScheme: .light) == nil)
        #expect(cache.entry(bookID: "book-1", coverVersionKey: "none", colorScheme: .light) == .fallbackToBrand)
        #expect(
            cache.entry(bookID: "book-3", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light)
        )

        // Invalidating leaves room for one entry without evicting live entries early.
        cache.invalidate(bookID: "book-3")
        cache.store(AppPalette.light, bookID: "book-extra", coverVersionKey: "none", colorScheme: .light)
        #expect(
            cache.entry(bookID: "book-4", coverVersionKey: "none", colorScheme: .light) == .resolved(AppPalette.light)
        )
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
        // 70 books * 4 written (keyIndex, scheme) pairs = 280 > maxEntries (256), forcing concurrent FIFO eviction.
        let bookCount = 70
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<12 {
                group.addTask {
                    for step in 0..<120 {
                        let bookID = "book-\((worker * 7 + step) % bookCount)"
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

        var nonNilCount = 0
        for bookIndex in 0..<bookCount {
            for keyIndex in 0..<4 {
                for scheme in [ColorScheme.light, ColorScheme.dark] {
                    let entry = cache.entry(
                        bookID: "book-\(bookIndex)",
                        coverVersionKey: "remote:\(keyIndex)",
                        colorScheme: scheme
                    )
                    let isWrittenPair = keyIndex.isMultiple(of: 2) == (scheme == .light)
                    if isWrittenPair == false {
                        #expect(entry == nil)
                    } else {
                        let isValidState =
                            entry == nil || entry == .fallbackToBrand || entry == .resolved(AppPalette.light)
                        #expect(isValidState)
                        if entry != nil {
                            nonNilCount += 1
                        }
                    }
                }
            }
        }
        #expect(nonNilCount <= BookCoverPaletteCache.maxEntries)

        cache.removeAll()
        for bookIndex in 0..<bookCount {
            for keyIndex in 0..<4 {
                for scheme in [ColorScheme.light, ColorScheme.dark] {
                    #expect(
                        cache.entry(
                            bookID: "book-\(bookIndex)",
                            coverVersionKey: "remote:\(keyIndex)",
                            colorScheme: scheme
                        ) == nil
                    )
                }
            }
        }

        let limit = BookCoverPaletteCache.maxEntries
        for index in 0..<limit {
            cache.store(AppPalette.light, bookID: "post-\(index)", coverVersionKey: "none", colorScheme: .light)
        }
        #expect(
            cache.entry(bookID: "post-0", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )
        #expect(
            cache.entry(bookID: "post-\(limit - 1)", coverVersionKey: "none", colorScheme: .light)
                == .resolved(AppPalette.light)
        )
    }

    @Test
    func concurrentStoreOnlyExercisesFIFOEvictionAndStaysBounded() async {
        let cache = BookCoverPaletteCache()
        let bookCount = 80
        let keysPerBook = 4
        let totalDistinctKeys = bookCount * keysPerBook
        #expect(totalDistinctKeys > BookCoverPaletteCache.maxEntries)

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for index in 0..<totalDistinctKeys where index % 8 == worker {
                        let bookID = "evict-book-\(index / keysPerBook)"
                        let versionKey = "remote:\(index % keysPerBook)"
                        let lookup = cache.lookup(bookID: bookID, coverVersionKey: versionKey, colorScheme: .light)
                        cache.store(
                            AppPalette.light,
                            bookID: bookID,
                            coverVersionKey: versionKey,
                            colorScheme: .light,
                            expectedGeneration: lookup.generation
                        )
                    }
                }
            }
        }

        func countLiveEntries(includeOverflow: Bool) -> Int {
            var count = 0
            for bookIndex in 0..<bookCount {
                for keyIndex in 0..<keysPerBook {
                    let entry = cache.entry(
                        bookID: "evict-book-\(bookIndex)",
                        coverVersionKey: "remote:\(keyIndex)",
                        colorScheme: .light
                    )
                    if let entry {
                        #expect(entry == .resolved(AppPalette.light))
                        count += 1
                    }
                }
            }
            if includeOverflow,
                let overflowEntry = cache.entry(
                    bookID: "book-overflow",
                    coverVersionKey: "remote:0",
                    colorScheme: .light
                )
            {
                #expect(overflowEntry == .resolved(AppPalette.dark))
                count += 1
            }
            return count
        }

        #expect(countLiveEntries(includeOverflow: false) == BookCoverPaletteCache.maxEntries)

        cache.store(AppPalette.dark, bookID: "book-overflow", coverVersionKey: "remote:0", colorScheme: .light)
        #expect(
            cache.entry(bookID: "book-overflow", coverVersionKey: "remote:0", colorScheme: .light)
                == .resolved(AppPalette.dark)
        )
        #expect(countLiveEntries(includeOverflow: true) == BookCoverPaletteCache.maxEntries)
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

        // Warm failingStore's own memory cache and the shared palette cache, then fail file protection after write.
        let failingStore = BookCoverFileStore(
            baseDirectory: tempDir,
            paletteCache: paletteCache,
            applyFileProtection: { _ in throw StubProtectionError() }
        )
        _ = try #require(
            await failingStore.loadOrFetchCoverImage(localPath: savedURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        _ = try #require(
            failingStore.cachedCoverImage(localPath: savedURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        paletteCache.store(AppPalette.light, bookID: "book-a", coverVersionKey: "blob:a", colorScheme: .light)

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
    func resolvePaletteRejectsOldCoverPixelsAfterSamePathOverwrite() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "palette-race-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paletteCache = BookCoverPaletteCache()
        let store = BookCoverFileStore(baseDirectory: tempDir, paletteCache: paletteCache)
        let redJPEG = try TestImageHelpers.makeSolidJPEGData(width: 200, height: 300, color: .red)
        let blueJPEG = try TestImageHelpers.makeSolidJPEGData(width: 240, height: 360, color: .blue)

        let fileURL = try store.saveCustomCover(bookID: "book-race", jpegData: redJPEG)
        let loadGeneration = paletteCache.generationToken(forBookID: "book-race")
        let loadedOutcome = await store.loadOrFetchCoverAssetOutcome(
            localPath: fileURL.path,
            remoteURL: nil,
            maxPixelSize: 162
        )
        guard case let .loaded(loadedAsset) = loadedOutcome else {
            Issue.record("Expected loaded cover asset outcome")
            return
        }
        let loadedStamp = try #require(loadedAsset.fileStamp)
        let cachedAsset = try #require(
            store.cachedCoverAsset(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162)
        )
        #expect(cachedAsset.fileStamp == loadedStamp)
        let loadedVersionKey = BookCoverPaletteCache.coverVersionKey(
            for: .local(path: fileURL.path),
            fileStamp: loadedStamp
        )

        // Isolate file-only overwrite without calling paletteCache.invalidate.
        try blueJPEG.write(to: fileURL, options: .atomic)
        let fileOnlyNewVersionKey = Self.versionKey(for: .local(path: fileURL.path))
        #expect(fileOnlyNewVersionKey != loadedVersionKey)

        let fileOnlyOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "book-race",
            source: .local(path: fileURL.path),
            cgImage: loadedAsset.image.cgImage,
            colorScheme: .light,
            cache: paletteCache,
            loadedVersionKey: loadedVersionKey,
            expectedGeneration: loadGeneration
        )
        #expect(fileOnlyOutcome == .staleCoverNeedsReload)
        #expect(
            paletteCache.entry(bookID: "book-race", coverVersionKey: fileOnlyNewVersionKey, colorScheme: .light) == nil
        )

        // Isolate generation-only invalidation with matching file stamp.
        let tokenBeforeInvalidate = paletteCache.generationToken(forBookID: "book-race")
        paletteCache.invalidate(bookID: "book-race")
        let generationOnlyOutcome = await BookCoverPaletteLogic.resolvePalette(
            bookID: "book-race",
            source: .local(path: fileURL.path),
            cgImage: loadedAsset.image.cgImage,
            colorScheme: .light,
            cache: paletteCache,
            loadedVersionKey: fileOnlyNewVersionKey,
            expectedGeneration: tokenBeforeInvalidate
        )
        #expect(generationOnlyOutcome == .staleCoverNeedsReload)
        #expect(
            paletteCache.entry(bookID: "book-race", coverVersionKey: fileOnlyNewVersionKey, colorScheme: .light) == nil
        )

        // Full saveCustomCover updates disk and invalidates both caches.
        _ = try store.saveCustomCover(bookID: "book-race", jpegData: redJPEG)
        #expect(store.cachedCoverAsset(localPath: fileURL.path, remoteURL: nil, maxPixelSize: 162) == nil)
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
        #expect(duplicateReport == false)
        let sourceChangeReport = reporter.shouldReport(image: firstImage, source: localA, for: "key-1")
        #expect(sourceChangeReport)
        let imageChangeReport = reporter.shouldReport(image: secondImage, source: localA, for: "key-1")
        #expect(imageChangeReport)
        let firstNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-1")
        #expect(firstNilReport)
        let duplicateNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-1")
        #expect(duplicateNilReport == false)
        let keyChangeNilReport = reporter.shouldReport(image: nil, source: .none, for: "key-2")
        #expect(keyChangeNilReport)
    }

    static func versionKey(for source: LoadedCoverSource) -> String {
        let fileStamp: String? =
            switch source {
            case let .encryptedBlob(_, localPath), let .local(localPath):
                BookCoverPaletteCache.localFileStamp(forPath: localPath)
            case .remote, .inline, .none:
                nil
            }
        return BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: fileStamp)
    }
}
