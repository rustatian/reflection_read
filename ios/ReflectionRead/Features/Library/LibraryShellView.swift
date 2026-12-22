import ReflectionReadCore
import SwiftData
import SwiftUI

enum LibraryRoute: Hashable {
    case addBook
    case bookDetail(String, BookDetailTab = .notes)
    #if DEBUG
        case bookAskMyNotes(String)
    #endif
}

struct LibraryShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.modelContext) private var modelContext

    @Query(
        filter: #Predicate<LocalBook> { $0.deletedAt == nil },
        sort: [SortDescriptor(\LocalBook.updatedAt, order: .reverse)]
    )
    private var activeBooks: [LocalBook]
    @Query private var storedEntitlements: [LocalEntitlement]

    let syncCoordinator: AppSyncCoordinator?
    let fallbackEntitlement: EntitlementInfo
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void
    let onSelectProfile: () -> Void
    var showsLatestNote = false
    #if DEBUG
        let previewInitialRoute: LibraryRoute?
    #endif

    private struct BookProgressSheetRequest: Identifiable {
        var id: String { book.id }
        let book: LocalBook
        let paletteOverride: AppPalette?
    }

    @State private var selectedFilter: LibraryFilter = .reading
    @State private var navigationPath: [LibraryRoute]
    @State private var activeAddBookViewModel: AddBookViewModel?
    @State private var progressSheetRequest: BookProgressSheetRequest?
    @State private var bookPendingDeletion: LocalBook?
    @State private var activeError: AppErrorPresentation?

    #if DEBUG
        init(
            syncCoordinator: AppSyncCoordinator?,
            fallbackEntitlement: EntitlementInfo = EntitlementInfo(tier: .free, status: .active),
            hasAIConsent: Bool = true,
            onRequestAIConsent: @escaping () -> Void = {},
            onUpgradeToPro: @escaping (String?) -> Void = { _ in },
            onSelectProfile: @escaping () -> Void,
            previewInitialRoute: LibraryRoute? = nil
        ) {
            self.syncCoordinator = syncCoordinator
            self.fallbackEntitlement = fallbackEntitlement
            self.hasAIConsent = hasAIConsent
            self.onRequestAIConsent = onRequestAIConsent
            self.onUpgradeToPro = onUpgradeToPro
            self.onSelectProfile = onSelectProfile
            self.previewInitialRoute = previewInitialRoute
            _navigationPath = State(initialValue: previewInitialRoute.map { [$0] } ?? [])
        }
    #else
        init(
            syncCoordinator: AppSyncCoordinator?,
            fallbackEntitlement: EntitlementInfo = EntitlementInfo(tier: .free, status: .active),
            hasAIConsent: Bool = true,
            onRequestAIConsent: @escaping () -> Void = {},
            onUpgradeToPro: @escaping (String?) -> Void = { _ in },
            onSelectProfile: @escaping () -> Void
        ) {
            self.syncCoordinator = syncCoordinator
            self.fallbackEntitlement = fallbackEntitlement
            self.hasAIConsent = hasAIConsent
            self.onRequestAIConsent = onRequestAIConsent
            self.onUpgradeToPro = onUpgradeToPro
            self.onSelectProfile = onSelectProfile
            _navigationPath = State(initialValue: [])
        }
    #endif

    private var isPro: Bool {
        storedEntitlements.first?.isActivePro(at: Date()) ?? fallbackEntitlement.isActivePro(at: Date())
    }

    private var readingCount: Int {
        activeBooks.count { $0.status == .reading }
    }

    private var readCount: Int {
        activeBooks.count { $0.status == .read }
    }

    private func count(for filter: LibraryFilter) -> Int {
        switch filter {
        case .reading: readingCount
        case .read: readCount
        case .all: activeBooks.count
        }
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let filteredBooks = activeBooks.filter { selectedFilter.matches($0.status) }

        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        topBar(palette: palette)
                    }
                    headerRow(palette: palette)
                    filterBar(palette: palette)

                    if filteredBooks.isEmpty && isReadOnly {
                        Text(activeBooks.isEmpty ? "No books saved on this device." : "No books match this filter.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)
                    } else if filteredBooks.isEmpty {
                        emptyStateCard(palette: palette)
                    } else {
                        LazyVStack(spacing: 14) {
                            if let firstBook = filteredBooks.first {
                                bookCard(for: firstBook)
                                if showsLatestNote {
                                    LatestSavedNoteView(bookID: firstBook.id)
                                }
                            }
                            ForEach(filteredBooks.dropFirst(), id: \.id) { book in
                                bookCard(for: book)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .refreshable {
                guard !isReadOnly else { return }
                await syncCoordinator?.syncNow(ignoreBackoff: true)
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .addBook:
                    if let viewModel = activeAddBookViewModel {
                        AddBookView(
                            viewModel: viewModel,
                            hasAIConsent: hasAIConsent,
                            onRequestAIConsent: onRequestAIConsent
                        )
                    } else {
                        Color.clear
                            .task {
                                activeAddBookViewModel = makeAddBookViewModel()
                            }
                    }
                case let .bookDetail(bookID, initialTab):
                    if let book = activeBooks.first(where: { $0.id == bookID }) {
                        BookDetailView(
                            book: book,
                            syncCoordinator: syncCoordinator,
                            hasAIConsent: hasAIConsent,
                            initialTab: initialTab,
                            onRequestAIConsent: onRequestAIConsent,
                            onUpgradeToPro: onUpgradeToPro,
                            onUpdateProgress: { palette in
                                progressSheetRequest = BookProgressSheetRequest(
                                    book: book,
                                    paletteOverride: palette
                                )
                            }
                        )
                    }
                #if DEBUG
                    case let .bookAskMyNotes(bookID):
                        if let book = activeBooks.first(where: { $0.id == bookID }) {
                            BookDetailView(
                                book: book,
                                syncCoordinator: syncCoordinator,
                                hasAIConsent: hasAIConsent,
                                initialTab: .notes,
                                initialShowAskMyNotes: true,
                                onRequestAIConsent: onRequestAIConsent,
                                onUpgradeToPro: onUpgradeToPro,
                                onUpdateProgress: { palette in
                                    progressSheetRequest = BookProgressSheetRequest(
                                        book: book,
                                        paletteOverride: palette
                                    )
                                }
                            )
                        }
                #endif
                }
            }
            .onChange(of: navigationPath) { _, newPath in
                if !newPath.contains(.addBook) {
                    activeAddBookViewModel = nil
                }
            }
            .sheet(item: $progressSheetRequest) { request in
                BookProgressSheetView(book: request.book) { mutation in
                    await applyBookUpdate(mutation)
                }
                .environment(\.bookPaletteOverride, request.paletteOverride)
                .presentationDetents([.medium, .large])
            }
            .confirmationDialog(
                "Delete Book?",
                isPresented: Binding(
                    get: { bookPendingDeletion != nil },
                    set: { if !$0 { bookPendingDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete book", role: .destructive) {
                    if let book = bookPendingDeletion {
                        bookPendingDeletion = nil
                        Task {
                            await deleteBook(book)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    bookPendingDeletion = nil
                }
            } message: {
                if let book = bookPendingDeletion {
                    Text("Remove \"\(book.title)\" and its local notes and quotes from your library?")
                }
            }
            .appErrorAlert($activeError, onUpgrade: onUpgradeToPro)
        }
    }

    private func topBar(palette: AppPalette) -> some View {
        HStack {
            HStack(spacing: 8) {
                BrandBookMarkView(size: 20)
                Text("Reflection Read")
                    .font(AppTypography.brandWordmark)
                    .foregroundStyle(palette.textPrimary)
            }

            Spacer()

            Button("Open profile", systemImage: "person.circle", action: onSelectProfile)
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(palette.textPrimary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
    }

    private func headerRow(palette: AppPalette) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(dynamicTypeSize.isAccessibilitySize ? "Library" : "My Library")
                    .font(AppTypography.screenTitle)
                    .foregroundStyle(palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)

                if !dynamicTypeSize.isAccessibilitySize {
                    Text("Books, notes and reflections that help me grow.")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
            }

            Spacer()

            Button("Add a book", systemImage: "plus") {
                openAddBook()
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(palette.onAccent)
            .frame(width: 52, height: 52)
            .background {
                Circle()
                    .fill(palette.accentGradient)
            }
            .disabled(isReadOnly)
            .opacity(isReadOnly ? 0.4 : 1)
        }
    }

    private func filterBar(palette: AppPalette) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases) { filter in
                    let isSelected = selectedFilter == filter
                    Button {
                        selectedFilter = filter
                    } label: {
                        Text(filter.title(count: count(for: filter)))
                            .font(.system(.subheadline, design: .default, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background {
                                Capsule()
                                    .fill(
                                        isSelected
                                            ? AnyShapeStyle(palette.accentGradient)
                                            : AnyShapeStyle(palette.surfaceSecondary))
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func bookCard(for book: LocalBook) -> some View {
        BookLibraryCardView(
            book: book,
            resolveEncryptedCover: {
                guard let syncCoordinator, let blobID = book.customCoverBlobID else {
                    return nil
                }
                return try? await syncCoordinator.downloadCustomCover(
                    bookID: book.id, blobID: blobID
                ).path
            },
            onOpenBook: {
                navigationPath.append(.bookDetail(book.id))
            },
            onUpdateProgress: {
                progressSheetRequest = BookProgressSheetRequest(book: book, paletteOverride: nil)
            },
            onToggleStatus: {
                Task {
                    await toggleBookStatus(book)
                }
            },
            onDelete: {
                bookPendingDeletion = book
            }
        )
    }

    private func emptyStateCard(palette: AppPalette) -> some View {
        let heading: String =
            switch selectedFilter {
            case .reading: activeBooks.isEmpty ? "Your bookshelf is ready" : "No books in progress"
            case .read: "No finished books yet"
            case .all: "Your bookshelf is ready"
            }

        let subtitle: String =
            switch selectedFilter {
            case .reading:
                activeBooks.isEmpty
                    ? "Add your current book to record voice or text thoughts offline and build structured reflections as you read."
                    : "Add a new book or mark an existing book as reading to track your progress here."
            case .read:
                "Books you finish appear here together with your reflections and key insights."
            case .all:
                "Add your current book to record voice or text thoughts offline and build structured reflections as you read."
            }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "books.vertical")
                    .font(.title3)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text(heading)
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            Text(subtitle)
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Add a book") {
                openAddBook()
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, 2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }

    private func openAddBook() {
        if !isPro && activeBooks.count >= SubscriptionProductCatalog.freeBookLimit {
            onUpgradeToPro(
                "Free accounts include up to \(SubscriptionProductCatalog.freeBookLimit) books. Upgrade to Pro for unlimited books and end-to-end encrypted cloud sync."
            )
            return
        }
        activeAddBookViewModel = makeAddBookViewModel()
        navigationPath.append(.addBook)
    }

    private func makeAddBookViewModel() -> AddBookViewModel {
        let coordinator = syncCoordinator
        let fallbackContext = modelContext
        let fallbackEntitlement = self.fallbackEntitlement
        let requestUpgrade = onUpgradeToPro
        let viewModel = AddBookViewModel(
            searchBooks: { query, isbn, limit throws(APIError) in
                guard let coordinator else { return [] }
                return try await coordinator.searchBooks(query: query, isbn: isbn, limit: limit)
            },
            suggestSkills: { title, author, subjects throws(APIError) in
                guard let coordinator else { return [] }
                return try await coordinator.suggestSkills(
                    title: title,
                    author: author,
                    subjects: subjects
                )
            },
            saveBook: { mutation, coverURLString, coverUpload throws(APIError) in
                let storedEntitlement = try? fallbackContext.fetch(FetchDescriptor<LocalEntitlement>()).first
                let hasProEntitlement =
                    storedEntitlement?.isActivePro(at: Date())
                    ?? fallbackEntitlement.isActivePro(at: Date())
                let currentActiveBookCount =
                    (try? fallbackContext.fetchCount(
                        FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil })
                    )) ?? 0
                if !hasProEntitlement && currentActiveBookCount >= SubscriptionProductCatalog.freeBookLimit {
                    let message =
                        "Free accounts include up to \(SubscriptionProductCatalog.freeBookLimit) books. Upgrade to Pro for unlimited books and end-to-end encrypted cloud sync."
                    requestUpgrade(message)
                    throw .proRequired(message)
                }
                if let coordinator {
                    return try await coordinator.addBook(
                        mutation,
                        coverURLString: coverURLString,
                        coverUpload: coverUpload
                    )
                }
                let localBook = LocalBook(
                    id: mutation.id,
                    catalogBookID: mutation.catalogBookID,
                    title: mutation.title,
                    author: mutation.author,
                    publishedYear: mutation.publishedYear,
                    pageCount: mutation.pageCount,
                    currentPage: mutation.currentPage,
                    progressPercent: mutation.status == .read ? 100 : 0,
                    status: mutation.status,
                    coverURLString: coverURLString,
                    customCoverLocalPath: coverUpload?.localFilePath,
                    skillNames: mutation.skills,
                    startedAt: mutation.startedAt,
                    finishedAt: mutation.finishedAt
                )
                fallbackContext.insert(localBook)
                try? fallbackContext.save()
                return mutation.id
            }
        )
        #if DEBUG
            if previewInitialRoute == .addBook {
                viewModel.configurePreviewState()
            }
        #endif
        return viewModel
    }

    private func applyBookUpdate(_ mutation: UpdateBookMutation) async -> String? {
        activeError = nil
        guard let syncCoordinator else {
            if let book = activeBooks.first(where: { $0.id == mutation.id }) {
                if let currentPage = mutation.currentPage { book.currentPage = currentPage }
                if let status = mutation.status { book.status = status }
                if case let .set(pages) = mutation.pageCount { book.pageCount = pages }
                if case .clear = mutation.pageCount { book.pageCount = nil }
                switch mutation.startedAt {
                case .unchanged: break
                case let .set(date): book.startedAt = date
                case .clear: book.startedAt = nil
                }
                switch mutation.finishedAt {
                case .unchanged: break
                case let .set(date): book.finishedAt = date
                case .clear: book.finishedAt = nil
                }
                book.progressPercent =
                    book.status == .read
                    ? 100
                    : (book.pageCount.map {
                        $0 > 0 ? min(100, Int((Double(book.currentPage) * 100.0 / Double($0)).rounded())) : 0
                    } ?? 0)
                book.updatedAt = Date()
                try? modelContext.save()
            }
            return nil
        }

        do {
            try await syncCoordinator.updateBook(mutation)
            return nil
        } catch {
            return AppErrorMapper.message(for: error, context: .updateBook)
        }
    }

    private func toggleBookStatus(_ book: LocalBook) async {
        let now = Date()
        let nextStatus: ReadingStatusValue = book.status == .read ? .reading : .read
        let nextPage: Int = nextStatus == .read ? (book.pageCount ?? book.currentPage) : book.currentPage
        let mutation = UpdateBookMutation(
            id: book.id,
            currentPage: nextPage,
            status: nextStatus,
            startedAt: book.startedAt == nil ? .set(now) : .unchanged,
            finishedAt: nextStatus == .read ? .set(now) : .clear
        )
        if let errorText = await applyBookUpdate(mutation) {
            activeError = AppErrorMapper.fromMessage(errorText, context: .updateBook, isRetryable: true)
                .withRetry { await toggleBookStatus(book) }
        }
    }

    private func deleteBook(_ book: LocalBook) async {
        activeError = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteBook(bookID: book.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .deleteBook)
                    .withRetry { await deleteBook(book) }
            }
        } else {
            book.deletedAt = Date()
            try? modelContext.save()
        }
    }
}

private struct LatestSavedNoteView: View {
    @Query private var notes: [LocalNote]

    init(bookID: String) {
        var query = FetchDescriptor<LocalNote>(
            predicate: #Predicate { $0.userBookID == bookID && $0.deletedAt == nil && $0.content != "" },
            sortBy: [SortDescriptor(\LocalNote.createdAt, order: .reverse)]
        )
        query.fetchLimit = 1
        _notes = Query(query)
    }

    var body: some View {
        if let note = notes.first {
            VStack(alignment: .leading, spacing: 8) {
                Text("Latest note")
                    .font(AppTypography.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(note.content)
                    .font(AppTypography.body)
                    .lineLimit(4)
                    .privacySensitive()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .editorialCard(cornerRadius: 20)
        }
    }
}
