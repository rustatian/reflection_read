import SwiftUI
import UIKit

struct CoverImageLoadReporter<Key: Equatable>: Equatable {
    private(set) var lastKey: Key?
    private(set) var lastImageID: ObjectIdentifier?
    private(set) var lastSource: LoadedCoverSource?

    mutating func shouldReport(image: UIImage?, source: LoadedCoverSource, for key: Key) -> Bool {
        let imageID = image.map(ObjectIdentifier.init)
        guard lastKey != key || lastImageID != imageID || lastSource != source else {
            return false
        }
        lastKey = key
        lastImageID = imageID
        lastSource = source
        return true
    }
}

struct LoadedCoverReport {
    let image: UIImage?
    let source: LoadedCoverSource
    let coverVersionKey: String?
    let generation: BookCoverPaletteCache.GenerationToken?
}

struct BookCoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.libraryTransfersEnabled) private var transfersEnabled
    let title: String
    let author: String
    let localPath: String?
    let remoteURL: URL?
    let encryptedBlobID: String?
    let resolveEncryptedCover: (@MainActor () async -> String?)?
    let inlineImageData: Data?
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 10
    let paletteBookID: String?
    let reloadNonce: Int
    let fileStore: BookCoverFileStore
    let paletteCache: BookCoverPaletteCache
    let onImageLoaded: (@MainActor (LoadedCoverReport) -> Void)?

    private struct CoverLoadKey: Equatable, Sendable {
        let localPath: String?
        let encryptedBlobID: String?
        let remoteURL: URL?
        let allowCatalogDownload: Bool
        let allowEncryptedDownload: Bool
        let maxPixelSize: Int
        let inlineImageData: Data?
        let reloadNonce: Int
    }

    @State private var loadedImage: UIImage?
    @State private var loadReporter = CoverImageLoadReporter<CoverLoadKey>()

    nonisolated init(
        title: String,
        author: String,
        localPath: String? = nil,
        remoteURL: URL? = nil,
        encryptedBlobID: String? = nil,
        resolveEncryptedCover: (@MainActor () async -> String?)? = nil,
        inlineImageData: Data? = nil,
        width: CGFloat = 76,
        height: CGFloat = 112,
        cornerRadius: CGFloat = 10,
        paletteBookID: String? = nil,
        reloadNonce: Int = 0,
        fileStore: BookCoverFileStore = .shared,
        paletteCache: BookCoverPaletteCache = .shared,
        onImageLoaded: (@MainActor (LoadedCoverReport) -> Void)? = nil
    ) {
        self.title = title
        self.author = author
        self.localPath = localPath
        self.remoteURL = remoteURL
        self.encryptedBlobID = encryptedBlobID
        self.resolveEncryptedCover = resolveEncryptedCover
        self.inlineImageData = inlineImageData
        self.width = width
        self.height = height
        self.cornerRadius = cornerRadius
        self.paletteBookID = paletteBookID
        self.reloadNonce = reloadNonce
        self.fileStore = fileStore
        self.paletteCache = paletteCache
        self.onImageLoaded = onImageLoaded
    }

    private nonisolated static func normalizedBlobID(_ blobID: String?) -> String? {
        guard let trimmed = blobID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var targetMaxPixelSize: Int {
        let maxDimension = max(width, height)
        return max(120, Int((maxDimension * 3).rounded(.up)))
    }

    private var loadTaskKey: CoverLoadKey {
        let normalizedBlob = Self.normalizedBlobID(encryptedBlobID)
        return CoverLoadKey(
            localPath: localPath,
            encryptedBlobID: normalizedBlob,
            remoteURL: remoteURL,
            allowCatalogDownload: remoteURL != nil && !isReadOnly,
            allowEncryptedDownload: normalizedBlob != nil && transfersEnabled,
            maxPixelSize: targetMaxPixelSize,
            inlineImageData: inlineImageData,
            reloadNonce: reloadNonce
        )
    }

    nonisolated static func synchronousCachedCoverImage(
        localPath: String?,
        remoteURL: URL?,
        encryptedBlobID: String?,
        maxPixelSize: Int,
        store: BookCoverFileStore = .shared
    ) -> UIImage? {
        synchronousCachedCover(
            localPath: localPath,
            remoteURL: remoteURL,
            encryptedBlobID: encryptedBlobID,
            maxPixelSize: maxPixelSize,
            store: store
        )?.asset.image
    }

    private nonisolated static func synchronousCachedCover(
        localPath: String?,
        remoteURL: URL?,
        encryptedBlobID: String?,
        maxPixelSize: Int,
        store: BookCoverFileStore = .shared
    ) -> (asset: LoadedCoverAsset, source: LoadedCoverSource)? {
        if let localPath, !localPath.isEmpty,
            let localAsset = store.cachedCoverAsset(
                localPath: localPath,
                remoteURL: nil,
                maxPixelSize: maxPixelSize
            )
        {
            return (localAsset, .local(path: localPath))
        }
        let hasLocalPath = !(localPath?.isEmpty ?? true)
        let hasEncryptedFallback = normalizedBlobID(encryptedBlobID) != nil
        if !hasLocalPath, !hasEncryptedFallback, let remoteURL,
            let remoteAsset = store.cachedCoverAsset(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: maxPixelSize
            )
        {
            return (remoteAsset, .remote(url: remoteURL))
        }
        return nil
    }

    private func resolvedDisplayImage(
        currentTaskKey: CoverLoadKey,
        pixelSize: Int
    ) -> UIImage? {
        if loadReporter.lastKey == currentTaskKey {
            return loadedImage
        }
        guard inlineImageData == nil else {
            return nil
        }
        return Self.synchronousCachedCoverImage(
            localPath: localPath,
            remoteURL: remoteURL,
            encryptedBlobID: encryptedBlobID,
            maxPixelSize: pixelSize,
            store: fileStore
        )
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let currentTaskKey = loadTaskKey
        let pixelSize = targetMaxPixelSize
        let displayImage = resolvedDisplayImage(
            currentTaskKey: currentTaskKey,
            pixelSize: pixelSize
        )

        Group {
            if let displayImage {
                Image(uiImage: displayImage)
                    .resizable()
                    .scaledToFill()
            } else {
                BookCoverPlaceholderView(
                    title: title,
                    author: author,
                    compact: width < 56
                )
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay {
            shape.stroke(palette.border.opacity(0.75), lineWidth: 1)
        }
        .task(id: currentTaskKey) {
            if let inlineImageData {
                let decoded = await Task.detached(priority: .userInitiated) {
                    BookCoverFileStore.decodeThumbnail(from: inlineImageData, maxPixelSize: pixelSize)
                }.value
                guard !Task.isCancelled else { return }
                recordLoadedImage(
                    decoded,
                    source: decoded == nil ? .none : .inline,
                    coverVersionKey: nil,
                    generation: nil,
                    for: currentTaskKey
                )
                return
            }

            let cachedGeneration = paletteBookID.map { paletteCache.generationToken(forBookID: $0) }
            if let cached = Self.synchronousCachedCover(
                localPath: localPath,
                remoteURL: remoteURL,
                encryptedBlobID: encryptedBlobID,
                maxPixelSize: pixelSize,
                store: fileStore
            ) {
                guard !Task.isCancelled else { return }
                let versionKey = BookCoverPaletteCache.coverVersionKey(
                    for: cached.source,
                    fileStamp: cached.asset.fileStamp
                )
                recordLoadedImage(
                    cached.asset.image,
                    source: cached.source,
                    coverVersionKey: versionKey,
                    generation: cachedGeneration,
                    for: currentTaskKey
                )
                return
            }

            let localGeneration = paletteBookID.map { paletteCache.generationToken(forBookID: $0) }
            if let localPath, !localPath.isEmpty,
                let localAsset = await fileStore.loadOrFetchCoverAsset(
                    localPath: localPath,
                    remoteURL: nil,
                    maxPixelSize: pixelSize
                )
            {
                guard !Task.isCancelled else { return }
                let source = LoadedCoverSource.local(path: localPath)
                let versionKey = BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: localAsset.fileStamp)
                recordLoadedImage(
                    localAsset.image,
                    source: source,
                    coverVersionKey: versionKey,
                    generation: localGeneration,
                    for: currentTaskKey
                )
                return
            }
            guard !Task.isCancelled else { return }

            if currentTaskKey.allowEncryptedDownload,
                let encryptedBlobID = currentTaskKey.encryptedBlobID,
                let resolveEncryptedCover,
                let decryptedPath = await resolveEncryptedCover()
            {
                guard !Task.isCancelled else { return }
                let encryptedGeneration = paletteBookID.map { paletteCache.generationToken(forBookID: $0) }
                if let encryptedAsset = await fileStore.loadOrFetchCoverAsset(
                    localPath: decryptedPath,
                    remoteURL: nil,
                    maxPixelSize: pixelSize
                ) {
                    guard !Task.isCancelled else { return }
                    let source = LoadedCoverSource.encryptedBlob(blobID: encryptedBlobID, localPath: decryptedPath)
                    let versionKey = BookCoverPaletteCache.coverVersionKey(
                        for: source,
                        fileStamp: encryptedAsset.fileStamp
                    )
                    recordLoadedImage(
                        encryptedAsset.image,
                        source: source,
                        coverVersionKey: versionKey,
                        generation: encryptedGeneration,
                        for: currentTaskKey
                    )
                    return
                }
            }
            guard !Task.isCancelled else { return }

            let remoteGeneration = paletteBookID.map { paletteCache.generationToken(forBookID: $0) }
            if let remoteURL,
                let remoteAsset = await fileStore.loadOrFetchCoverAsset(
                    localPath: nil,
                    remoteURL: remoteURL,
                    maxPixelSize: pixelSize,
                    allowDownload: currentTaskKey.allowCatalogDownload
                )
            {
                guard !Task.isCancelled else { return }
                let source = LoadedCoverSource.remote(url: remoteURL)
                let versionKey = BookCoverPaletteCache.coverVersionKey(for: source, fileStamp: remoteAsset.fileStamp)
                recordLoadedImage(
                    remoteAsset.image,
                    source: source,
                    coverVersionKey: versionKey,
                    generation: remoteGeneration,
                    for: currentTaskKey
                )
                return
            }
            guard !Task.isCancelled else { return }
            recordLoadedImage(nil, source: .none, coverVersionKey: nil, generation: nil, for: currentTaskKey)
        }
    }

    private func recordLoadedImage(
        _ image: UIImage?,
        source: LoadedCoverSource,
        coverVersionKey: String?,
        generation: BookCoverPaletteCache.GenerationToken?,
        for key: CoverLoadKey
    ) {
        let shouldReport = loadReporter.shouldReport(image: image, source: source, for: key)
        loadedImage = image
        if shouldReport {
            onImageLoaded?(
                LoadedCoverReport(
                    image: image,
                    source: source,
                    coverVersionKey: coverVersionKey,
                    generation: generation
                )
            )
        }
    }
}

private struct BookCoverPlaceholderView: View {
    let title: String
    let author: String
    let compact: Bool

    var body: some View {
        let style = EditorialCoverStyle.forTitle(title)
        let displayTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)

        ZStack {
            style.background

            VStack(spacing: compact ? 2 : 6) {
                if displayTitle.isEmpty {
                    Image(systemName: "book.closed")
                        .font(compact ? .caption : .title2)
                        .foregroundStyle(style.accent.opacity(0.75))
                        .accessibilityHidden(true)
                } else {
                    Text(displayTitle)
                        .font(.system(size: compact ? 8 : 13, weight: .bold, design: .serif))
                        .foregroundStyle(style.titleColor)
                        .multilineTextAlignment(.center)
                        .lineLimit(compact ? 3 : 4)
                        .minimumScaleFactor(0.72)

                    if !compact && !displayAuthor.isEmpty {
                        Rectangle()
                            .fill(style.accent.opacity(0.45))
                            .frame(width: 24, height: 1.5)

                        Text(displayAuthor.uppercased())
                            .font(.system(size: 7.5, weight: .semibold, design: .default))
                            .tracking(0.6)
                            .foregroundStyle(style.authorColor)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.horizontal, compact ? 4 : 8)
            .padding(.vertical, compact ? 4 : 10)
        }
    }
}

private struct EditorialCoverStyle {
    let background: Color
    let titleColor: Color
    let authorColor: Color
    let accent: Color

    static func forTitle(_ title: String) -> EditorialCoverStyle {
        let styles: [EditorialCoverStyle] = [
            EditorialCoverStyle(
                background: Color(red: 0.961, green: 0.933, blue: 0.875),
                titleColor: Color(red: 0.678, green: 0.220, blue: 0.145),
                authorColor: Color(red: 0.176, green: 0.176, blue: 0.165),
                accent: Color(red: 0.678, green: 0.220, blue: 0.145)
            ),
            EditorialCoverStyle(
                background: Color(red: 0.949, green: 0.898, blue: 0.788),
                titleColor: Color(red: 0.153, green: 0.231, blue: 0.176),
                authorColor: Color(red: 0.341, green: 0.275, blue: 0.176),
                accent: Color(red: 0.729, green: 0.502, blue: 0.216)
            ),
            EditorialCoverStyle(
                background: Color(red: 0.902, green: 0.929, blue: 0.898),
                titleColor: Color(red: 0.133, green: 0.251, blue: 0.184),
                authorColor: Color(red: 0.263, green: 0.341, blue: 0.290),
                accent: Color(red: 0.165, green: 0.306, blue: 0.212)
            ),
            EditorialCoverStyle(
                background: Color(red: 0.969, green: 0.855, blue: 0.259),
                titleColor: Color(red: 0.086, green: 0.110, blue: 0.125),
                authorColor: Color(red: 0.196, green: 0.224, blue: 0.235),
                accent: Color(red: 0.086, green: 0.110, blue: 0.125)
            ),
        ]
        let hash = title.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return styles[abs(hash) % styles.count]
    }
}
