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
    let onImageLoaded: (@MainActor (UIImage?, LoadedCoverSource) -> Void)?

    private struct CoverLoadKey: Equatable, Sendable {
        let localPath: String?
        let encryptedBlobID: String?
        let remoteURL: URL?
        let allowCatalogDownload: Bool
        let allowEncryptedDownload: Bool
        let maxPixelSize: Int
        let inlineImageData: Data?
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
        onImageLoaded: (@MainActor (UIImage?, LoadedCoverSource) -> Void)? = nil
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
        self.onImageLoaded = onImageLoaded
    }

    private var targetMaxPixelSize: Int {
        let maxDimension = max(width, height)
        return max(120, Int((maxDimension * 3).rounded(.up)))
    }

    private var loadTaskKey: CoverLoadKey {
        CoverLoadKey(
            localPath: localPath,
            encryptedBlobID: encryptedBlobID,
            remoteURL: remoteURL,
            allowCatalogDownload: remoteURL != nil && !isReadOnly,
            allowEncryptedDownload: encryptedBlobID != nil && transfersEnabled,
            maxPixelSize: targetMaxPixelSize,
            inlineImageData: inlineImageData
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
        )?.image
    }

    private nonisolated static func synchronousCachedCover(
        localPath: String?,
        remoteURL: URL?,
        encryptedBlobID: String?,
        maxPixelSize: Int,
        store: BookCoverFileStore = .shared
    ) -> (image: UIImage, source: LoadedCoverSource)? {
        if let localPath, !localPath.isEmpty,
            let localImage = store.cachedCoverImage(
                localPath: localPath,
                remoteURL: nil,
                maxPixelSize: maxPixelSize
            )
        {
            return (localImage, .local(path: localPath))
        }
        let hasLocalPath = !(localPath?.isEmpty ?? true)
        let hasEncryptedFallback = !(encryptedBlobID?.isEmpty ?? true)
        if !hasLocalPath, !hasEncryptedFallback, let remoteURL,
            let remoteImage = store.cachedCoverImage(
                localPath: nil,
                remoteURL: remoteURL,
                maxPixelSize: maxPixelSize
            )
        {
            return (remoteImage, .remote(url: remoteURL))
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
            maxPixelSize: pixelSize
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
                recordLoadedImage(decoded, source: decoded == nil ? .none : .inline, for: currentTaskKey)
                return
            }

            if let cached = Self.synchronousCachedCover(
                localPath: localPath,
                remoteURL: remoteURL,
                encryptedBlobID: encryptedBlobID,
                maxPixelSize: pixelSize
            ) {
                guard !Task.isCancelled else { return }
                recordLoadedImage(cached.image, source: cached.source, for: currentTaskKey)
                return
            }

            if let localPath, !localPath.isEmpty,
                let localImage = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                    localPath: localPath,
                    remoteURL: nil,
                    maxPixelSize: pixelSize
                )
            {
                guard !Task.isCancelled else { return }
                recordLoadedImage(localImage, source: .local(path: localPath), for: currentTaskKey)
                return
            }
            guard !Task.isCancelled else { return }

            if currentTaskKey.allowEncryptedDownload,
                let encryptedBlobID,
                !encryptedBlobID.isEmpty,
                let resolveEncryptedCover,
                let decryptedPath = await resolveEncryptedCover()
            {
                guard !Task.isCancelled else { return }
                if let encryptedImage = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                    localPath: decryptedPath,
                    remoteURL: nil,
                    maxPixelSize: pixelSize
                ) {
                    guard !Task.isCancelled else { return }
                    recordLoadedImage(
                        encryptedImage,
                        source: .encryptedBlob(blobID: encryptedBlobID, localPath: decryptedPath),
                        for: currentTaskKey
                    )
                    return
                }
            }
            guard !Task.isCancelled else { return }

            if let remoteURL,
                let remoteImage = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                    localPath: nil,
                    remoteURL: remoteURL,
                    maxPixelSize: pixelSize,
                    allowDownload: currentTaskKey.allowCatalogDownload
                )
            {
                guard !Task.isCancelled else { return }
                recordLoadedImage(remoteImage, source: .remote(url: remoteURL), for: currentTaskKey)
                return
            }
            guard !Task.isCancelled else { return }
            recordLoadedImage(nil, source: .none, for: currentTaskKey)
        }
    }

    private func recordLoadedImage(_ image: UIImage?, source: LoadedCoverSource, for key: CoverLoadKey) {
        let shouldReport = loadReporter.shouldReport(image: image, source: source, for: key)
        loadedImage = image
        if shouldReport {
            onImageLoaded?(image, source)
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
