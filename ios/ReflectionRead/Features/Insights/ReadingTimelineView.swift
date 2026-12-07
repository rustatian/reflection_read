import ReflectionReadCore
import SwiftData
import SwiftUI

struct ReadingTimelineBookFingerprint: Equatable {
    let id: String
    let title: String
    let author: String
    let coverURLString: String?
    let customCoverLocalPath: String?
    let customCoverBlobID: String?
    let statusRaw: String
    let skillNames: [String]
    let startedAt: Date?
    let finishedAt: Date?
    let createdAt: Date
    let updatedAt: Date
    let deletedAt: Date?

    init(_ book: LocalBook) {
        id = book.id
        title = book.title
        author = book.author
        coverURLString = book.coverURLString
        customCoverLocalPath = book.customCoverLocalPath
        customCoverBlobID = book.customCoverBlobID
        statusRaw = book.statusRaw
        skillNames = book.skillNames
        startedAt = book.startedAt
        finishedAt = book.finishedAt
        createdAt = book.createdAt
        updatedAt = book.updatedAt
        deletedAt = book.deletedAt
    }
}

struct ReadingTimelineCacheKey: Equatable {
    let selectedYear: Int
    let books: [ReadingTimelineBookFingerprint]

    init(selectedYear: Int, books: [LocalBook]) {
        self.selectedYear = selectedYear
        self.books = books.map(ReadingTimelineBookFingerprint.init)
    }
}

@MainActor
final class ReadingTimelineCache {
    struct CachedState {
        let entries: [TimelineEntryDTO]
        let booksByID: [String: LocalBook]
    }

    private var cachedKey: ReadingTimelineCacheKey?
    private var cachedState: CachedState?

    func resolve(
        for key: ReadingTimelineCacheKey,
        compute: () -> CachedState
    ) -> CachedState {
        if cachedKey == key, let cachedState {
            return cachedState
        }
        let state = compute()
        cachedKey = key
        cachedState = state
        return state
    }
}

struct ReadingTimelineView: View {
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme

    @Query(
        filter: #Predicate<LocalBook> { $0.deletedAt == nil },
        sort: [SortDescriptor(\LocalBook.updatedAt, order: .reverse)]
    )
    private var activeBooks: [LocalBook]

    let syncCoordinator: AppSyncCoordinator?

    @State private var selectedYear: Int
    @State private var timelineCache = ReadingTimelineCache()

    init(
        syncCoordinator: AppSyncCoordinator?,
        initialYear: Int = Calendar.current.component(.year, from: Date())
    ) {
        self.syncCoordinator = syncCoordinator
        _selectedYear = State(initialValue: initialYear)
    }

    private var currentYear: Int {
        Calendar.current.component(.year, from: Date())
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let cacheKey = ReadingTimelineCacheKey(
            selectedYear: selectedYear,
            books: activeBooks
        )
        let resolved = timelineCache.resolve(for: cacheKey) {
            let entries = InsightsLocalCalculator.compute(
                books: activeBooks,
                actions: [],
                snapshot: nil,
                period: .year,
                year: selectedYear
            ).timeline
            let booksByID = Dictionary(
                activeBooks.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            return ReadingTimelineCache.CachedState(
                entries: entries,
                booksByID: booksByID
            )
        }

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("My Reading Timeline")
                    .font(AppTypography.screenTitle)
                    .foregroundStyle(palette.textPrimary)

                yearSelector(palette: palette)

                if resolved.entries.isEmpty {
                    emptyYearCard(palette: palette)
                } else {
                    timelineRows(
                        entries: resolved.entries,
                        booksByID: resolved.booksByID,
                        palette: palette
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
    }

    private func yearSelector(palette: AppPalette) -> some View {
        HStack(spacing: 16) {
            Spacer()

            Button("Previous year", systemImage: "chevron.left") {
                selectedYear -= 1
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(palette.textSecondary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .buttonStyle(.plain)

            Text(String(selectedYear))
                .font(.system(.title3, design: .serif, weight: .semibold).monospacedDigit())
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background {
                    Capsule()
                        .fill(palette.surface)
                        .stroke(palette.border, lineWidth: 1)
                }

            Button("Next year", systemImage: "chevron.right") {
                if selectedYear < currentYear + 1 {
                    selectedYear += 1
                }
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(selectedYear < currentYear + 1 ? palette.textSecondary : palette.textSecondary.opacity(0.35))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .buttonStyle(.plain)
            .disabled(selectedYear >= currentYear + 1)

            Spacer()
        }
    }

    private func timelineRows(
        entries: [TimelineEntryDTO],
        booksByID: [String: LocalBook],
        palette: AppPalette
    ) -> some View {
        let monthSymbols = calendar.shortMonthSymbols
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries.enumerated(), id: \.element.id) { index, entry in
                let isLast = index == entries.count - 1
                let monthLabel = (1...monthSymbols.count).contains(entry.month) ? monthSymbols[entry.month - 1] : ""
                let localBook = booksByID[entry.userBookID]

                HStack(alignment: .top, spacing: 12) {
                    Text(monthLabel)
                        .font(.system(.subheadline, design: .default, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 36, alignment: .leading)
                        .padding(.top, 4)

                    VStack(spacing: 0) {
                        Circle()
                            .fill(palette.accent)
                            .frame(width: 10, height: 10)
                            .padding(.top, 8)

                        if !isLast {
                            Rectangle()
                                .fill(palette.border)
                                .frame(width: 1.5)
                                .frame(maxHeight: .infinity)
                                .padding(.top, 4)
                        }
                    }
                    .frame(width: 14)

                    HStack(alignment: .top, spacing: 12) {
                        BookCoverView(
                            title: entry.title,
                            author: entry.author,
                            localPath: localBook?.customCoverLocalPath,
                            remoteURL: entry.coverURL ?? localBook?.coverURL,
                            encryptedBlobID: localBook?.customCoverBlobID,
                            resolveEncryptedCover: {
                                guard let syncCoordinator, let book = localBook, let blobID = book.customCoverBlobID else { return nil }
                                return try? await syncCoordinator.downloadCustomCover(bookID: book.id, blobID: blobID).path
                            },
                            width: 48,
                            height: 70,
                            cornerRadius: 6
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title)
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(2)

                            Text(entry.author)
                                .font(AppTypography.footnote)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)

                            if !entry.skills.isEmpty {
                                FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                    ForEach(entry.skills.prefix(4), id: \.self) { skill in
                                        SkillChipView(title: skill)
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .editorialCard(cornerRadius: 16)
                    .padding(.bottom, isLast ? 0 : 16)
                }
            }
        }
    }

    private func emptyYearCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No books recorded in \(String(selectedYear))")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Text("Books you start or finish in \(String(selectedYear)) appear along your yearly timeline.")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }
}
