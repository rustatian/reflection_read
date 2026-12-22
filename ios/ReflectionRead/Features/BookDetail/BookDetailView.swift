import ReflectionReadCore
import SwiftData
import SwiftUI

private enum BookDetailSheet: Identifiable {
    case newTextNote
    case editNote(LocalNote)
    case newQuote
    case viewQuote(LocalQuote)
    case editQuote(LocalQuote)
    case askMyNotes
    case progress

    var id: String {
        switch self {
        case .newTextNote: "new-text-note"
        case let .editNote(note): "edit-note-\(note.id)"
        case .newQuote: "new-quote"
        case let .viewQuote(quote): "view-quote-\(quote.id)"
        case let .editQuote(quote): "edit-quote-\(quote.id)"
        case .askMyNotes: "ask-my-notes"
        case .progress: "progress"
        }
    }
}

private enum SheetFollowUpAction {
    case editQuote(LocalQuote)
    case deleteQuote(LocalQuote)
    case jumpToNote(String)
    case requestAIConsent
    case upgradeToPro(String?)
}

private struct NoteHighlightRequest: Equatable {
    let noteID: String
    let token = UUID()
}

private struct DecorativeOpeningQuoteShape: Shape {
    private static let twinSpacingRatio: CGFloat = 1.1267
    private static let totalWidthRatio: CGFloat = 1.0 + twinSpacingRatio

    func path(in rect: CGRect) -> Path {
        let glyphWidth = rect.width / Self.totalWidthRatio
        let glyphHeight = rect.height
        var path = Path()
        addGlyph(to: &path, originX: rect.minX, originY: rect.minY, width: glyphWidth, height: glyphHeight)
        addGlyph(
            to: &path,
            originX: rect.minX + glyphWidth * Self.twinSpacingRatio,
            originY: rect.minY,
            width: glyphWidth,
            height: glyphHeight
        )
        return path
    }

    private func addGlyph(
        to path: inout Path,
        originX: CGFloat,
        originY: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * width, y: originY + y * height)
        }

        path.move(to: point(0.8547, 0.0000))
        path.addCurve(to: point(0.9046, 0.1295), control1: point(0.8813, 0.0381), control2: point(0.8863, 0.0872))
        path.addCurve(to: point(0.3750, 0.4664), control1: point(0.6719, 0.2017), control2: point(0.4518, 0.3171))
        path.addCurve(to: point(0.7473, 0.4929), control1: point(0.4883, 0.4868), control2: point(0.6340, 0.4578))
        path.addCurve(to: point(1.0000, 0.7275), control1: point(0.9131, 0.5312), control2: point(0.9994, 0.6325))
        path.addCurve(to: point(0.5007, 1.0000), control1: point(1.0143, 0.8763), control2: point(0.7741, 1.0101))
        path.addCurve(to: point(0.0002, 0.6594), control1: point(0.1717, 1.0049), control2: point(-0.0278, 0.8231))
        path.addCurve(to: point(0.1673, 0.2961), control1: point(-0.0008, 0.5332), control2: point(0.0517, 0.4056))
        path.addCurve(to: point(0.8547, 0.0000), control1: point(0.3191, 0.1547), control2: point(0.5763, 0.0520))
        path.closeSubpath()
    }
}

struct BookDetailView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.libraryTransfersEnabled) private var transfersEnabled
    @Environment(\.modelContext) private var modelContext
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    @Query private var bookNotes: [LocalNote]
    @Query private var bookQuotes: [LocalQuote]
    @Query private var bookAskThreads: [LocalAskNoteThread]
    @Query private var bookLegacyAskMessages: [LocalAskNoteMessage]

    let book: LocalBook
    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void
    let onSaveProgress: (UpdateBookMutation) async -> String?

    @Namespace private var segmentPositions
    @State private var selectedTab: BookDetailTab
    @State private var selectedFilter: BookNotesFilter = .allTime
    @State private var recorder: VoiceRecorderController
    @State private var audioPlayer: VoiceAudioPlayerController
    @State private var activeSheet: BookDetailSheet?
    @State private var pendingSheetAction: SheetFollowUpAction?
    @State private var notePendingDeletion: LocalNote?
    @State private var showDeleteNoteDialog = false
    @State private var selectedQuotesSort: BookQuotesSort = .newest
    @State private var quotePendingDeletion: LocalQuote?
    @State private var showDeleteQuoteDialog = false
    @State private var pendingScrollRequest: NoteHighlightRequest?
    @State private var activeHighlight: NoteHighlightRequest?
    @State private var retryingNoteIDs: Set<String> = []
    @State private var activeError: AppErrorPresentation?
    @State private var loadedCover: LoadedBookCover?
    @State private var resolvedCoverPalette: ResolvedCoverPaletteState?
    @State private var coverReloadNonce = 0
    @State private var staleCoverReloadCount = 0

    init(
        book: LocalBook,
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool,
        initialTab: BookDetailTab = .notes,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void = { _ in },
        onSaveProgress: @escaping (UpdateBookMutation) async -> String?
    ) {
        self.init(
            book: book,
            syncCoordinator: syncCoordinator,
            hasAIConsent: hasAIConsent,
            initialTab: initialTab,
            initialSheet: nil,
            onRequestAIConsent: onRequestAIConsent,
            onUpgradeToPro: onUpgradeToPro,
            onSaveProgress: onSaveProgress
        )
    }

    #if DEBUG
        init(
            book: LocalBook,
            syncCoordinator: AppSyncCoordinator?,
            hasAIConsent: Bool,
            initialTab: BookDetailTab = .notes,
            initialShowAskMyNotes: Bool,
            onRequestAIConsent: @escaping () -> Void,
            onUpgradeToPro: @escaping (String?) -> Void = { _ in },
            onSaveProgress: @escaping (UpdateBookMutation) async -> String?
        ) {
            self.init(
                book: book,
                syncCoordinator: syncCoordinator,
                hasAIConsent: hasAIConsent,
                initialTab: initialTab,
                initialSheet: initialShowAskMyNotes ? .askMyNotes : nil,
                onRequestAIConsent: onRequestAIConsent,
                onUpgradeToPro: onUpgradeToPro,
                onSaveProgress: onSaveProgress
            )
        }
    #endif

    private init(
        book: LocalBook,
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool,
        initialTab: BookDetailTab,
        initialSheet: BookDetailSheet?,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void,
        onSaveProgress: @escaping (UpdateBookMutation) async -> String?
    ) {
        self.book = book
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        self.onSaveProgress = onSaveProgress
        _selectedTab = State(initialValue: initialTab)
        _activeSheet = State(initialValue: initialSheet)

        let targetBookID = book.id
        _bookNotes = Query(
            filter: #Predicate<LocalNote> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalNote.createdAt, order: .reverse)]
        )
        _bookQuotes = Query(
            filter: #Predicate<LocalQuote> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalQuote.createdAt, order: .reverse)]
        )
        _bookAskThreads = Query(
            filter: #Predicate<LocalAskNoteThread> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [
                SortDescriptor(\LocalAskNoteThread.updatedAt, order: .reverse),
                SortDescriptor(\LocalAskNoteThread.id, order: .reverse),
            ]
        )
        var legacyAskDescriptor = FetchDescriptor<LocalAskNoteMessage>(
            predicate: #Predicate {
                $0.userBookID == targetBookID && $0.threadID == nil && $0.deletedAt == nil
            }
        )
        legacyAskDescriptor.fetchLimit = 1
        _bookLegacyAskMessages = Query(legacyAskDescriptor)
        _recorder = State(initialValue: VoiceRecorderController())
        _audioPlayer = State(
            initialValue: VoiceAudioPlayerController { noteID throws(APIError) in
                guard let syncCoordinator else {
                    throw .unavailable("Audio download is unavailable in preview mode.")
                }
                return try await syncCoordinator.downloadVoiceNoteAudio(noteID: noteID)
            }
        )
    }

    private var filteredNotes: [LocalNote] {
        let now = Date()
        return bookNotes.filter { selectedFilter.matches($0, now: now) }
    }

    private var progressText: LocalizedStringResource {
        if let pageCount = book.pageCount, pageCount > 0 {
            "\(book.currentPage) of ^[\(pageCount) page](inflect: true) · \(book.progressPercent)%"
        } else {
            "\(book.progressPercent)%"
        }
    }

    private var progressAccessibilityLabel: LocalizedStringResource {
        if let pageCount = book.pageCount, pageCount > 0 {
            "Reading progress \(book.currentPage) of ^[\(pageCount) page](inflect: true), \(book.progressPercent) percent"
        } else {
            "Reading progress \(book.progressPercent) percent"
        }
    }

    private func handleCoverImageLoaded(_ report: LoadedCoverReport, bookID: String, request: BookCoverRequest) {
        if let image = report.image {
            loadedCover = LoadedBookCover(
                bookID: bookID,
                request: request,
                source: report.source,
                image: image,
                loadedVersionKey: report.coverVersionKey,
                loadedGeneration: report.generation
            )
        } else if loadedCover?.bookID == bookID, loadedCover?.request == request {
            loadedCover = nil
        }
    }

    private func handleStaleCoverDetected(_ staleCover: LoadedBookCover) {
        guard staleCoverReloadCount < 2 else { return }
        switch staleCover.source {
        case let .local(path), let .encryptedBlob(_, path):
            BookCoverFileStore.shared.invalidateCache(forLocalPath: path)
        case .remote, .inline, .none:
            break
        }
        if let current = loadedCover,
            current.image === staleCover.image,
            current.source == staleCover.source,
            current.bookID == staleCover.bookID
        {
            loadedCover = nil
        }
        staleCoverReloadCount += 1
        coverReloadNonce &+= 1
    }

    var body: some View {
        let currentCoverRequest = BookCoverRequest(
            localPath: book.customCoverLocalPath,
            encryptedBlobID: book.customCoverBlobID,
            remoteURL: book.coverURL
        )
        let activeLoadedCover = BookCoverPaletteLogic.activeCover(
            loadedCover,
            bookID: book.id,
            request: currentCoverRequest
        )
        let bookPaletteOverride = BookCoverPaletteLogic.paletteOverride(
            from: resolvedCoverPalette,
            bookID: book.id,
            source: activeLoadedCover?.source,
            colorScheme: colorScheme
        )
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        ScrollViewReader { scrollProxy in
            scrollContent(palette: palette)
                .task(id: pendingScrollRequest) {
                    guard let request = pendingScrollRequest else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    if reduceMotion {
                        scrollProxy.scrollTo(request.noteID, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            scrollProxy.scrollTo(request.noteID, anchor: .center)
                        }
                    }
                    activeHighlight = request
                    pendingScrollRequest = nil
                }
                .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
                    sheetContent(sheet)
                        .environment(\.bookPaletteOverride, bookPaletteOverride)
                }
        }
        .modifier(
            BookCoverPaletteModifier(
                bookID: book.id,
                loadedCover: activeLoadedCover,
                resolvedState: $resolvedCoverPalette,
                onPaletteResolved: {
                    staleCoverReloadCount = 0
                },
                onStaleCoverDetected: handleStaleCoverDetected
            )
        )
        .onChange(of: currentCoverRequest) { _, _ in
            staleCoverReloadCount = 0
        }
        .task(id: activeHighlight) {
            guard let current = activeHighlight else { return }
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled, activeHighlight == current {
                if reduceMotion {
                    activeHighlight = nil
                } else {
                    withAnimation(.easeOut(duration: 0.3)) {
                        activeHighlight = nil
                    }
                }
            }
        }
        .onChange(of: recorder.errorMessage) { _, message in
            guard let message else { return }
            recorder.errorMessage = nil
            activeError = AppErrorMapper.fromMessage(message, context: .recordVoice)
        }
        .onChange(of: audioPlayer.errorPresentation) { _, presentation in
            guard let presentation else { return }
            audioPlayer.errorPresentation = nil
            activeError = presentation
        }
        .appErrorAlert($activeError, onUpgrade: onUpgradeToPro)
    }

    @ViewBuilder
    private func sheetContent(_ sheet: BookDetailSheet) -> some View {
        switch sheet {
        case .newTextNote:
            TextEditorSheetView(
                title: "New thought",
                placeholder: "Write your thought...",
                accessibilityLabel: "Thought content",
                savingAccessibilityLabel: "Saving thought",
                lineLimit: 6...14,
                characterLimit: NoteFormValidator.maxNoteContentLength,
                characterCounterThreshold: 15_000,
                saveButtonTitle: "Save thought",
                validate: NoteFormValidator.validate
            ) { content in
                await createTextNote(content: content)
            }
            .presentationDetents([.medium, .large])

        case let .editNote(note):
            TextEditorSheetView(
                title: note.kind == .voice ? "Edit transcript" : "Edit thought",
                placeholder: "Write your thought...",
                accessibilityLabel: "Thought content",
                savingAccessibilityLabel: "Saving thought",
                initialText: note.content,
                lineLimit: 6...14,
                characterLimit: NoteFormValidator.maxNoteContentLength,
                characterCounterThreshold: 15_000,
                saveButtonTitle: "Save changes",
                validate: NoteFormValidator.validate
            ) { updatedContent in
                await updateNote(note, content: updatedContent)
            }
            .presentationDetents([.medium, .large])

        case .newQuote:
            QuoteEditorSheetView(
                title: "Add quote",
                saveButtonTitle: "Save quote"
            ) { input in
                await createQuote(input)
            }
            .presentationDetents([.large])

        case let .viewQuote(quote):
            QuoteDetailSheetView(
                quote: quote,
                bookTitle: book.title,
                bookAuthor: book.author,
                onEdit: {
                    pendingSheetAction = .editQuote(quote)
                },
                onDelete: {
                    pendingSheetAction = .deleteQuote(quote)
                }
            )
            .presentationDetents([.medium, .large])

        case let .editQuote(quote):
            QuoteEditorSheetView(
                title: "Edit quote",
                initialText: quote.text,
                initialLocation: quote.location ?? "",
                initialNote: quote.note ?? "",
                saveButtonTitle: "Save changes"
            ) { updatedInput in
                await updateQuote(quote, input: updatedInput)
            }
            .presentationDetents([.large])

        case .askMyNotes:
            AskMyNotesSheetView(
                userBookID: book.id,
                bookTitle: book.title,
                notes: bookNotes,
                hasAIConsent: hasAIConsent,
                onAsk: askBookNotes,
                onRenameThread: renameAskBookNotesThread,
                onDeleteThread: deleteAskBookNotesThread,
                onSelectNote: { noteID in
                    pendingSheetAction = .jumpToNote(noteID)
                },
                onRequestAIConsent: {
                    pendingSheetAction = .requestAIConsent
                    activeSheet = nil
                },
                onUpgradeToPro: { reason in
                    pendingSheetAction = .upgradeToPro(reason)
                    activeSheet = nil
                }
            )
            .presentationDetents([.large])

        case .progress:
            BookProgressSheetView(book: book, onSave: onSaveProgress)
                .presentationDetents([.medium, .large])
        }
    }

    private func scrollContent(palette: AppPalette) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                bookHeader(palette: palette)
                segmentedToggle(palette: palette)
                    .padding(.horizontal, 20)

                ZStack(alignment: .topLeading) {
                    selectedSection(palette: palette)
                        .id(selectedTab)
                        .transition(.opacity)
                }
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .refreshable {
            guard !isReadOnly else { return }
            await syncCoordinator?.syncNow(ignoreBackoff: true)
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Write text note", systemImage: "square.and.pencil") {
                        stopOrCancelAudio()
                        activeSheet = .newTextNote
                    }
                    Button("Add quote", systemImage: "quote.opening") {
                        stopOrCancelAudio()
                        activeSheet = .newQuote
                    }
                    Button("Update progress", systemImage: "slider.horizontal.3") {
                        stopOrCancelAudio()
                        activeSheet = .progress
                    }
                    if transfersEnabled, syncCoordinator != nil {
                        Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                            Task {
                                await syncCoordinator?.syncNow(ignoreBackoff: true)
                            }
                        }
                    }
                } label: {
                    Label("Book actions", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .disabled(isReadOnly)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            switch selectedTab {
            case _ where isReadOnly:
                EmptyView()
            case .notes:
                VoiceRecorderDockView(
                    recorder: recorder,
                    onStartRecording: {
                        audioPlayer.stop()
                        activeError = nil
                        Task {
                            _ = await recorder.startRecording()
                        }
                    },
                    onStopAndSave: {
                        if let completed = recorder.stopAndFinalize() {
                            Task {
                                await persistVoiceRecording(completed)
                            }
                        }
                    },
                    onCancelRecording: {
                        recorder.cancelRecording()
                    },
                    onWriteTextNote: {
                        stopOrCancelAudio()
                        activeSheet = .newTextNote
                    }
                )
                .padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
                .background(palette.canvas, ignoresSafeAreaEdges: .bottom)
                .transition(.opacity)

            case .quotes:
                Button {
                    activeSheet = .newQuote
                } label: {
                    Label("Add quote", systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .fixedSize(horizontal: false, vertical: true)
                .background(palette.canvas, ignoresSafeAreaEdges: .bottom)
                .transition(.opacity)

            case .reflection:
                EmptyView()
            }
        }
        .onAppear {
            recorder.onAutoFinalize = { completed in
                Task {
                    await persistVoiceRecording(completed)
                }
            }
        }
        .onDisappear {
            recorder.onAutoFinalize = nil
            stopOrCancelAudio()
        }
        .confirmationDialog(
            "Delete Note?",
            isPresented: $showDeleteNoteDialog,
            titleVisibility: .visible,
            presenting: notePendingDeletion
        ) { note in
            Button("Delete note", role: .destructive) {
                notePendingDeletion = nil
                Task {
                    await deleteNote(note)
                }
            }
            Button("Cancel", role: .cancel) {
                notePendingDeletion = nil
            }
        } message: { _ in
            Text("This removes the note and any local voice recording from your device.")
        }
        .confirmationDialog(
            "Delete Quote?",
            isPresented: $showDeleteQuoteDialog,
            titleVisibility: .visible,
            presenting: quotePendingDeletion
        ) { quote in
            Button("Delete quote", role: .destructive) {
                quotePendingDeletion = nil
                Task {
                    await deleteQuote(quote)
                }
            }
            Button("Cancel", role: .cancel) {
                quotePendingDeletion = nil
            }
        } message: { _ in
            Text("This removes the saved quote from your library.")
        }
    }

    private func bookHeader(palette: AppPalette) -> some View {
        let currentBookID = book.id
        let currentLocalPath = book.customCoverLocalPath
        let currentRemoteURL = book.coverURL
        let currentBlobID = book.customCoverBlobID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentRequest = BookCoverRequest(
            localPath: currentLocalPath,
            encryptedBlobID: currentBlobID,
            remoteURL: currentRemoteURL
        )
        let showsDecorativeQuote = dynamicTypeSize < .xxLarge
        let quoteTrailingClearance: CGFloat = showsDecorativeQuote ? 96 : 0
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            BookCoverView(
                title: book.title,
                author: book.author,
                localPath: currentLocalPath,
                remoteURL: currentRemoteURL,
                encryptedBlobID: currentBlobID,
                resolveEncryptedCover: {
                    guard let syncCoordinator, let currentBlobID, !currentBlobID.isEmpty else { return nil }
                    return try? await syncCoordinator.downloadCustomCover(bookID: currentBookID, blobID: currentBlobID)
                        .path
                },
                width: 68,
                height: 98,
                cornerRadius: 8,
                paletteBookID: currentBookID,
                reloadNonce: coverReloadNonce,
                onImageLoaded: { report in
                    handleCoverImageLoaded(report, bookID: currentBookID, request: currentRequest)
                }
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .font(AppTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, quoteTrailingClearance)

                Text(book.author)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, quoteTrailingClearance)

                if showsDecorativeQuote {
                    Spacer(minLength: 4)
                }

                Button {
                    stopOrCancelAudio()
                    activeSheet = .progress
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(progressText)
                            .font(AppTypography.footnote.monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.trailing, quoteTrailingClearance)

                        ProportionalFillBarView(
                            fraction: Double(min(100, max(0, book.progressPercent))) / 100.0,
                            height: 6
                        )
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .bottomLeading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(isReadOnly)
                .accessibilityLabel(progressAccessibilityLabel)
                .accessibilityHint(isReadOnly ? "" : "Update reading progress")
            }
            .frame(maxWidth: .infinity, minHeight: showsDecorativeQuote ? 98 : nil, alignment: .topLeading)
        }
        .padding(.horizontal, 20)
        .padding(.top, showsDecorativeQuote ? 18 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topTrailing) {
            if showsDecorativeQuote {
                DecorativeOpeningQuoteShape()
                    .fill(palette.accent)
                    .frame(width: 126, height: 107)
                    .padding(.trailing, -22)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func selectedSection(palette: AppPalette) -> some View {
        switch selectedTab {
        case .notes:
            notesSection(palette: palette)
        case .quotes:
            BookQuotesTabView(
                quotes: bookQuotes,
                bookTitle: book.title,
                selectedSort: $selectedQuotesSort,
                onOpenQuote: { quote in
                    activeSheet = .viewQuote(quote)
                },
                onEditQuote: { quote in
                    activeSheet = .editQuote(quote)
                },
                onCopyQuote: { quote in
                    quote.copyToPasteboard()
                },
                onDeleteQuote: { quote in
                    quotePendingDeletion = quote
                    showDeleteQuoteDialog = true
                }
            )
        case .reflection:
            BookReflectionTabView(
                book: book,
                bookNotes: bookNotes,
                syncCoordinator: syncCoordinator,
                hasAIConsent: hasAIConsent,
                onRequestAIConsent: onRequestAIConsent,
                onUpgradeToPro: onUpgradeToPro
            )
        }
    }

    private func segmentedToggle(palette: AppPalette) -> some View {
        let vertical = dynamicTypeSize.isAccessibilitySize
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            segmentButtons(palette: palette)
        }
        .background(alignment: .bottom) {
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func segmentButtons(palette: AppPalette) -> some View {
        segmentButton(
            tab: .notes,
            title: bookNotes.isEmpty ? "Notes" : "Notes (\(bookNotes.count))",
            systemImage: nil,
            palette: palette
        )

        segmentButton(
            tab: .quotes,
            title: bookQuotes.isEmpty ? "Quotes" : "Quotes (\(bookQuotes.count))",
            systemImage: nil,
            palette: palette
        )

        segmentButton(
            tab: .reflection,
            title: "Reflection",
            systemImage: "sparkles",
            palette: palette
        )
    }

    private func segmentButton(
        tab: BookDetailTab,
        title: String,
        systemImage: String?,
        palette: AppPalette
    ) -> some View {
        let isSelected = selectedTab == tab
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        return Button {
            guard !isSelected else { return }
            if selectedTab == .notes { stopOrCancelAudio() }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(AppTypography.subheadline.weight(isSelected ? .bold : .medium))
                    .lineLimit(isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(isAccessibilitySize ? 1 : 0.8)
                    .fixedSize(horizontal: false, vertical: isAccessibilitySize)
                if let systemImage, !isAccessibilitySize {
                    Image(systemName: systemImage)
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, isAccessibilitySize ? 0 : 8)
            .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: isAccessibilitySize ? .leading : .center)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule()
                        .fill(palette.accent)
                        .frame(height: 2.5)
                        .matchedGeometryEffect(id: "selected-tab-indicator", in: segmentPositions)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func notesSection(palette: AppPalette) -> some View {
        let notes = filteredNotes

        return VStack(alignment: .leading, spacing: 12) {
            if !isReadOnly || !bookAskThreads.isEmpty || !bookLegacyAskMessages.isEmpty {
                askMyNotesButton(palette: palette)
            }

            HStack {
                Text("My notes (\(notes.count))")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Menu {
                    ForEach(BookNotesFilter.allCases) { filter in
                        Button {
                            selectedFilter = filter
                        } label: {
                            if selectedFilter == filter {
                                Label(filter.title, systemImage: "checkmark")
                            } else {
                                Text(filter.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedFilter.title)
                            .font(AppTypography.footnote)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
            }

            if isReadOnly && bookNotes.isEmpty {
                Text("No notes saved on this device.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
            } else if notes.isEmpty {
                emptyNotesCard(palette: palette)
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(notes, id: \.id) { note in
                        BookNoteCardView(
                            note: note,
                            audioPlayer: audioPlayer,
                            hasAIConsent: hasAIConsent,
                            isSummarizing: syncCoordinator?.summarizingNoteIDs.contains(note.id) ?? false,
                            canRefreshSummary: syncCoordinator != nil && note.hasContent,
                            isHighlighted: activeHighlight?.noteID == note.id,
                            onTogglePlayback: {
                                Task {
                                    await audioPlayer.togglePlayback(
                                        noteID: note.id,
                                        localAudioPath: note.localAudioPath,
                                        allowDownload: transfersEnabled
                                    )
                                }
                            },
                            onSeek: { fraction in
                                audioPlayer.seek(noteID: note.id, fraction: fraction)
                            },
                            onEdit: {
                                stopOrCancelAudio()
                                activeSheet = .editNote(note)
                            },
                            onRetryTranscription: {
                                Task {
                                    await retryTranscription(note)
                                }
                            },
                            onRequestConsent: onRequestAIConsent,
                            onUpgradeToPro: { reason in
                                onUpgradeToPro(reason)
                            },
                            onRefreshSummary: {
                                refreshSummary(for: note)
                            },
                            onDelete: {
                                notePendingDeletion = note
                                showDeleteNoteDialog = true
                            }
                        )
                        .id(note.id)
                    }
                }
            }
        }
    }

    private func askMyNotesButton(palette: AppPalette) -> some View {
        Button {
            stopOrCancelAudio()
            activeSheet = .askMyNotes
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.onAccent)
                    .frame(width: 38, height: 38)
                    .background(palette.buttonBackground, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Ask My Notes")
                        .font(AppTypography.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)

                    Text(askMyNotesSubtitle)
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 56)
            .editorialCard(cornerRadius: 16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens chat to ask questions across this book's notes")
    }

    private var askMyNotesSubtitle: LocalizedStringKey {
        let savedChatCount = bookAskThreads.count + (bookLegacyAskMessages.isEmpty ? 0 : 1)
        let hasHistory = savedChatCount > 0
        if isReadOnly {
            return "View ^[\(savedChatCount) saved chat](inflect: true) offline"
        }
        if !hasAIConsent {
            return hasHistory
                ? "Cloud AI is off. View saved chats or review settings."
                : "Cloud AI is off. Tap to review settings."
        }
        if !bookNotes.contains(where: \.hasContent) {
            return hasHistory
                ? "View saved chats. Add a note to ask more."
                : "Save a note first to ask questions."
        }
        if hasHistory {
            return "^[\(savedChatCount) saved chat](inflect: true)"
        }
        return "Ask questions across your saved thoughts"
    }

    private func askBookNotes(
        threadID: String,
        adoptLegacyMessages: Bool,
        question: String,
        questionMessageID: String,
        questionCreatedAt: Date,
        history: [StatelessChatTurnInput]
    ) async throws(APIError) -> SavedAskBookNotesExchange {
        guard let syncCoordinator else {
            throw .unavailable("Ask My Notes is unavailable in preview mode.")
        }
        return try await syncCoordinator.askBookNotes(
            userBookID: book.id,
            threadID: threadID,
            adoptLegacyMessages: adoptLegacyMessages,
            question: question,
            questionMessageID: questionMessageID,
            questionCreatedAt: questionCreatedAt,
            history: history
        )
    }

    private func renameAskBookNotesThread(threadID: String?, title: String) async throws(APIError) -> String {
        guard let syncCoordinator else {
            throw .unavailable("Ask My Notes is unavailable in preview mode.")
        }
        return try await syncCoordinator.renameAskBookNotesThread(
            userBookID: book.id,
            threadID: threadID,
            title: title
        )
    }

    private func deleteAskBookNotesThread(threadID: String?) async throws(APIError) {
        guard let syncCoordinator else {
            throw .unavailable("Ask My Notes is unavailable in preview mode.")
        }
        try await syncCoordinator.deleteAskBookNotesThread(userBookID: book.id, threadID: threadID)
    }

    private func stopOrCancelAudio() {
        audioPlayer.stop()
        let canPersistRecording = (syncCoordinator?.hasActiveUser ?? true) && book.deletedAt == nil
        if canPersistRecording, recorder.isRecording, let completed = recorder.stopAndFinalize() {
            Task {
                await persistVoiceRecording(completed)
            }
        } else {
            recorder.cancelRecording()
        }
    }

    private func requestAIConsentOrQueue() {
        if activeSheet != nil {
            pendingSheetAction = .requestAIConsent
        } else {
            onRequestAIConsent()
        }
    }

    private func requestUpgradeToProOrQueue(_ reason: String?) {
        if activeSheet != nil {
            pendingSheetAction = .upgradeToPro(reason)
        } else {
            onUpgradeToPro(reason)
        }
    }

    private func handleSheetDismiss() {
        guard let action = pendingSheetAction else { return }
        pendingSheetAction = nil

        switch action {
        case let .editQuote(quote):
            activeSheet = .editQuote(quote)
        case let .deleteQuote(quote):
            quotePendingDeletion = quote
            showDeleteQuoteDialog = true
        case let .jumpToNote(targetNoteID):
            selectedTab = .notes
            if !filteredNotes.contains(where: { $0.id == targetNoteID }) {
                selectedFilter = .allTime
            }
            pendingScrollRequest = NoteHighlightRequest(noteID: targetNoteID)
        case .requestAIConsent:
            onRequestAIConsent()
        case let .upgradeToPro(reason):
            onUpgradeToPro(reason)
        }
    }

    private func emptyNotesCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.and.mic")
                    .font(.headline)
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text(bookNotes.isEmpty ? "Capture your first thought" : "No notes match this filter")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            Text(
                bookNotes.isEmpty
                    ? "Tap Record a thought below to save a voice note offline, or tap the pencil icon to write a text note."
                    : "Switch the filter above to see all notes for this book."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func createTextNote(content: String) async -> String? {
        activeError = nil
        let now = Date()
        let mutation = CreateTextNoteMutation(
            id: UUIDv7.generate(now: now),
            userBookID: book.id,
            content: content,
            createdAt: now
        )

        if let syncCoordinator {
            do {
                let noteID = try await syncCoordinator.createTextNote(mutation)
                scheduleSummaryIfConsented(
                    noteID: noteID,
                    content: mutation.content,
                    syncCoordinator: syncCoordinator
                )
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveNote)
            }
        }

        let localNote = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .text,
            content: mutation.content,
            transcriptionStatus: .ready,
            createdAt: mutation.createdAt,
            updatedAt: now,
            contentUpdatedAt: now
        )
        modelContext.insert(localNote)
        book.notesCount = bookNotes.count + 1
        try? modelContext.save()
        return nil
    }

    private func persistVoiceRecording(_ completed: CompletedVoiceRecording) async {
        activeError = nil

        let mutation = VoiceNoteUploadMutation(
            id: completed.noteID,
            userBookID: book.id,
            localAudioPath: completed.fileURL.path,
            audioDurationSec: completed.durationSec,
            audioSizeBytes: completed.sizeBytes,
            waveformPeaks: completed.waveformPeaks,
            createdAt: completed.createdAt
        )

        if let syncCoordinator {
            let shouldAttemptImmediateTranscription = preferOnDeviceSpeech || hasAIConsent
            do {
                _ = try await syncCoordinator.createVoiceNote(
                    mutation,
                    isTranscribing: shouldAttemptImmediateTranscription
                )
            } catch {
                try? FileManager.default.removeItem(at: completed.fileURL)
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .saveNote)
                return
            }

            guard shouldAttemptImmediateTranscription else {
                return
            }

            await runClientVoiceTranscription(
                noteID: mutation.id,
                audioURL: completed.fileURL,
                durationSeconds: completed.durationSec,
                syncCoordinator: syncCoordinator
            )
            return
        }

        let localNote = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .voice,
            content: "",
            waveformPeaks: mutation.waveformPeaks,
            audioDurationSec: mutation.audioDurationSec,
            audioSizeBytes: mutation.audioSizeBytes,
            localAudioPath: mutation.localAudioPath,
            transcriptionStatus: preferOnDeviceSpeech ? .processing : .failed,
            createdAt: mutation.createdAt,
            updatedAt: completed.createdAt
        )
        modelContext.insert(localNote)
        book.notesCount = bookNotes.count + 1
        try? modelContext.save()

        if preferOnDeviceSpeech {
            let transcript = try? await AppleSpeechAnalyzerTranscriber.shared.transcribeFile(
                at: completed.fileURL,
                contextualTerms: [book.title, book.author]
            )
            let trimmed = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let now = Date()
            if !trimmed.isEmpty {
                localNote.content = trimmed
                localNote.contentUpdatedAt = now
                localNote.transcriptionStatus = .ready
                localNote.transcriptionError = nil
            } else {
                localNote.transcriptionStatus = .failed
            }
            localNote.updatedAt = now
            try? modelContext.save()
        }
    }

    private func runClientVoiceTranscription(
        noteID: String,
        audioURL: URL,
        durationSeconds: Int,
        syncCoordinator: AppSyncCoordinator
    ) async {
        let outcome = await syncCoordinator.transcribeVoiceNote(
            audioURL: audioURL,
            durationSeconds: durationSeconds,
            bookTitle: book.title,
            bookAuthor: book.author,
            preferOnDevice: preferOnDeviceSpeech,
            allowCloudAI: hasAIConsent
        )
        switch outcome {
        case let .transcribed(text, _):
            do {
                try await syncCoordinator.updateNote(noteID: noteID, content: text)
                scheduleSummaryIfConsented(
                    noteID: noteID,
                    content: text,
                    syncCoordinator: syncCoordinator
                )
            } catch .notFound {
                // Ignore transcription results for notes deleted while transcription was in flight.
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .saveNote)
            }
        case .localOnlyNoCloud:
            try? await syncCoordinator.markVoiceTranscriptionFailed(
                noteID: noteID,
                message: "Turn on Cloud AI or an offline speech language to transcribe this recording."
            )
        case .deferredToOutbox:
            try? await syncCoordinator.markVoiceTranscriptionFailed(
                noteID: noteID,
                message:
                    "Transcription is unavailable right now. Your audio stays saved on this device. Tap Retry in a moment."
            )
        case let .failed(apiError):
            if apiError == .consentRequired {
                try? await syncCoordinator.markVoiceTranscriptionFailed(
                    noteID: noteID,
                    message: "Turn on Cloud AI to transcribe this voice note."
                )
                if retryingNoteIDs.contains(noteID) {
                    requestAIConsentOrQueue()
                }
            } else {
                let cleanMessage = AppErrorMapper.message(for: apiError, context: .transcribeVoice)
                try? await syncCoordinator.markVoiceTranscriptionFailed(
                    noteID: noteID,
                    message: cleanMessage
                )
                if apiError.isMonthlyQuotaExceeded {
                    requestUpgradeToProOrQueue(cleanMessage)
                }
            }
        }
    }

    private func updateNote(_ note: LocalNote, content: String) async -> String? {
        activeError = nil
        if let syncCoordinator {
            let contentChanged = note.content != content
            let missingSummary = note.trimmedSummary == nil
            do {
                try await syncCoordinator.updateNote(noteID: note.id, content: content)
                if contentChanged || missingSummary {
                    scheduleSummaryIfConsented(
                        noteID: note.id,
                        content: content,
                        syncCoordinator: syncCoordinator
                    )
                }
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveNote)
            }
        }

        let now = Date()
        if note.content != content {
            note.aiSummary = nil
            note.contentUpdatedAt = now
        } else if note.contentUpdatedAt == nil {
            note.contentUpdatedAt = note.updatedAt
        }
        note.content = content
        if note.kind == .voice {
            note.transcriptionStatus = .ready
            note.transcriptionError = nil
        }
        note.updatedAt = now
        try? modelContext.save()
        return nil
    }

    private func scheduleSummaryIfConsented(
        noteID: String,
        content: String,
        syncCoordinator: AppSyncCoordinator
    ) {
        guard hasAIConsent else { return }
        syncCoordinator.scheduleNoteSummary(
            noteID: noteID,
            content: content,
            bookTitle: book.title,
            bookAuthor: book.author
        )
    }

    private func refreshSummary(for note: LocalNote) {
        guard let syncCoordinator, note.hasContent else { return }
        guard hasAIConsent else {
            onRequestAIConsent()
            return
        }
        let content = note.content
        activeError = nil
        syncCoordinator.scheduleNoteSummary(
            noteID: note.id,
            content: content,
            bookTitle: book.title,
            bookAuthor: book.author
        ) { apiError in
            if apiError == .consentRequired {
                requestAIConsentOrQueue()
            } else if apiError.isMonthlyQuotaExceeded {
                requestUpgradeToProOrQueue(AppErrorMapper.message(for: apiError, context: .summarizeNote))
            } else {
                activeError = AppErrorMapper.map(apiError, context: .summarizeNote)
                    .withRetry { refreshSummary(for: note) }
            }
        }
    }

    private func retryTranscription(_ note: LocalNote) async {
        guard retryingNoteIDs.insert(note.id).inserted else { return }
        defer { retryingNoteIDs.remove(note.id) }
        activeError = nil

        guard preferOnDeviceSpeech || hasAIConsent else {
            onRequestAIConsent()
            return
        }

        if let syncCoordinator {
            let audioURL: URL
            if let localPath = note.localAudioPath,
                !localPath.isEmpty,
                await VoiceAudioPlayerController.fileExists(atPath: localPath)
            {
                audioURL = URL(fileURLWithPath: localPath)
            } else {
                guard transfersEnabled else {
                    activeError = AppErrorMapper.fromMessage(
                        VoiceAudioPlayerController.missingRecordingMessage,
                        context: .transcribeVoice
                    )
                    return
                }
                do {
                    audioURL = try await syncCoordinator.downloadVoiceNoteAudio(noteID: note.id)
                } catch {
                    if AppErrorMapper.isCancellation(error) {
                        try? await syncCoordinator.markVoiceTranscriptionFailed(
                            noteID: note.id,
                            message: "Transcription was cancelled. Tap Retry to try again."
                        )
                        return
                    }
                    let message = AppErrorMapper.message(for: error, context: .transcribeVoice)
                    try? await syncCoordinator.markVoiceTranscriptionFailed(noteID: note.id, message: message)
                    activeError = AppErrorMapper.map(error, context: .transcribeVoice)
                        .withRetry { await retryTranscription(note) }
                    return
                }
            }

            try? await syncCoordinator.markVoiceTranscriptionProcessing(noteID: note.id)
            await runClientVoiceTranscription(
                noteID: note.id,
                audioURL: audioURL,
                durationSeconds: note.audioDurationSec ?? 1,
                syncCoordinator: syncCoordinator
            )
            return
        }

        if preferOnDeviceSpeech,
            let localPath = note.localAudioPath,
            !localPath.isEmpty,
            await VoiceAudioPlayerController.fileExists(atPath: localPath)
        {
            let fileURL = URL(fileURLWithPath: localPath)
            let transcript = try? await AppleSpeechAnalyzerTranscriber.shared.transcribeFile(
                at: fileURL,
                contextualTerms: [book.title, book.author]
            )
            let trimmed = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                _ = await updateNote(note, content: trimmed)
            }
        }
    }

    private func deleteNote(_ note: LocalNote) async {
        if audioPlayer.playingNoteID == note.id || audioPlayer.loadingNoteID == note.id {
            audioPlayer.stop()
        }
        activeError = nil

        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteNote(noteID: note.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .deleteNote)
                    .withRetry { await deleteNote(note) }
            }
        } else {
            if let path = note.localAudioPath, !path.isEmpty {
                try? FileManager.default.removeItem(atPath: path)
            }
            note.deletedAt = Date()
            book.notesCount = max(0, bookNotes.count - 1)
            try? modelContext.save()
        }
    }

    private func createQuote(_ input: ValidatedQuoteInput) async -> String? {
        activeError = nil
        let now = Date()
        let mutation = CreateQuoteMutation(
            id: UUIDv7.generate(now: now),
            userBookID: book.id,
            text: input.text,
            location: input.location,
            note: input.note,
            createdAt: now
        )

        if let syncCoordinator {
            do {
                _ = try await syncCoordinator.createQuote(mutation)
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveQuote)
            }
        }

        let localQuote = LocalQuote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            text: mutation.text,
            location: mutation.location,
            note: mutation.note,
            createdAt: mutation.createdAt,
            updatedAt: now
        )
        modelContext.insert(localQuote)
        try? modelContext.save()
        return nil
    }

    private func updateQuote(_ quote: LocalQuote, input: ValidatedQuoteInput) async -> String? {
        activeError = nil
        if let syncCoordinator {
            let mutation = UpdateQuoteMutation(
                id: quote.id,
                text: input.text,
                location: input.location,
                note: input.note
            )
            do {
                try await syncCoordinator.updateQuote(mutation)
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveQuote)
            }
        }

        quote.text = input.text
        quote.location = input.location
        quote.note = input.note
        quote.updatedAt = Date()
        try? modelContext.save()
        return nil
    }

    private func deleteQuote(_ quote: LocalQuote) async {
        activeError = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteQuote(quoteID: quote.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .deleteQuote)
                    .withRetry { await deleteQuote(quote) }
            }
        } else {
            let now = Date()
            quote.deletedAt = now
            quote.updatedAt = now
            try? modelContext.save()
        }
    }
}
