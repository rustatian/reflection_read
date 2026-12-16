import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class AddBookViewModel {
    typealias SearchBooksAction = @MainActor (String, String?, Int) async throws(APIError) -> [BookSearchItemDTO]
    typealias SuggestSkillsAction = @MainActor (String, String, [String]) async throws(APIError) -> [String]
    typealias SaveBookAction =
        @MainActor (AddBookMutation, String?, BookCoverUploadMutation?) async throws(APIError) -> String

    var searchQuery = ""
    private(set) var searchResults: [BookSearchItemDTO] = []
    private(set) var isSearching = false
    var searchErrorMessage: String?
    var searchNoticeMessage: String?

    var selectedCatalogBookID: String?
    var remoteCoverURL: URL?
    private(set) var customCoverJPEGData: Data?

    var title = ""
    var author = ""
    var yearText = ""
    var pagesText = ""
    var status: ReadingStatusValue = .reading

    private(set) var skills: [String] = []
    var newSkillText = ""
    var isAddingSkill = false
    var showSkillsInfo = false
    private(set) var isSuggestingSkills = false
    var hasAIConsent = false {
        didSet {
            if !hasAIConsent { suggestSkillsTask?.cancel() }
        }
    }

    var validationErrorMessage: String?
    var saveErrorMessage: String?
    var coverPhotoErrorMessage: String?
    private(set) var isSaving = false

    private(set) var searchTask: Task<Void, Never>?
    private(set) var suggestSkillsTask: Task<Void, Never>?

    private let searchBooksAction: SearchBooksAction
    private let suggestSkillsAction: SuggestSkillsAction
    private let saveBookAction: SaveBookAction
    private let coverFileStore: BookCoverFileStore
    private let debounceDuration: Duration

    private var hasUserModifiedSkills = false
    private var suppressedDebounceQuery: String?
    private var searchGeneration = 0
    private var suggestSkillsGeneration = 0

    init(
        searchBooks: @escaping SearchBooksAction,
        suggestSkills: @escaping SuggestSkillsAction,
        saveBook: @escaping SaveBookAction,
        coverFileStore: BookCoverFileStore = .shared,
        debounceDuration: Duration = .milliseconds(350)
    ) {
        self.searchBooksAction = searchBooks
        self.suggestSkillsAction = suggestSkills
        self.saveBookAction = saveBook
        self.coverFileStore = coverFileStore
        self.debounceDuration = debounceDuration
    }

    var canSubmit: Bool {
        !isSaving
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func onSearchQueryChanged() {
        if let suppressed = suppressedDebounceQuery, suppressed == searchQuery {
            suppressedDebounceQuery = nil
            return
        }
        suppressedDebounceQuery = nil

        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        searchErrorMessage = nil
        searchNoticeMessage = nil

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            searchResults = []
            isSearching = false
            return
        }

        let delay = debounceDuration
        let searchAction = searchBooksAction
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }

            self.isSearching = true
            defer {
                if self.searchGeneration == generation {
                    self.isSearching = false
                }
            }

            do {
                let isbn = BookFormValidator.normalizedISBN(from: trimmed)
                let results = try await searchAction(isbn == nil ? trimmed : "", isbn, 8)
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchResults = results
                if results.isEmpty {
                    self.searchNoticeMessage = "No matching books found. You can enter the details manually below."
                }
            } catch APIError.cancelled {
                return
            } catch {
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchResults = []
                self.searchErrorMessage = AppErrorMapper.message(for: error, context: .searchBooks)
            }
        }
    }

    func clearSearch() {
        suppressedDebounceQuery = nil
        searchTask?.cancel()
        searchGeneration += 1
        searchQuery = ""
        searchResults = []
        searchErrorMessage = nil
        searchNoticeMessage = nil
        isSearching = false
    }

    func searchByScannedISBN(_ rawBarcode: String) {
        searchNoticeMessage = nil
        guard let isbn = BookFormValidator.normalizedISBN(from: rawBarcode) else {
            searchErrorMessage = "Scanned barcode is not a valid ISBN."
            return
        }

        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        if searchQuery != isbn {
            suppressedDebounceQuery = isbn
            searchQuery = isbn
        }
        searchErrorMessage = nil
        searchNoticeMessage = nil

        let searchAction = searchBooksAction
        searchTask = Task { [weak self] in
            guard let self else { return }
            self.isSearching = true
            defer {
                if self.searchGeneration == generation {
                    self.isSearching = false
                }
            }

            do {
                let results = try await searchAction("", isbn, 5)
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchResults = results
                if results.count == 1, let only = results.first {
                    self.selectSearchResult(only)
                } else if results.isEmpty {
                    self.searchNoticeMessage =
                        "No book found for ISBN \(isbn). You can enter the details manually below."
                }
            } catch APIError.cancelled {
                return
            } catch {
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchErrorMessage = AppErrorMapper.message(for: error, context: .searchBooks)
            }
        }
    }

    func selectSearchResult(_ item: BookSearchItemDTO) {
        selectedCatalogBookID = item.catalogBookID
        searchResults = []
        title = item.title
        author = item.author
        yearText = item.publishedYear.map(String.init) ?? ""
        pagesText = item.pageCount.map(String.init) ?? ""
        remoteCoverURL = item.coverURL
        validationErrorMessage = nil
        saveErrorMessage = nil

        hasUserModifiedSkills = false
        suggestSkillsTask?.cancel()
        suggestSkillsGeneration += 1
        isSuggestingSkills = false
        skills = []

        let sanitized = BookFormValidator.sanitizeSuggestedSkills(item.suggestedSkills)
        if !sanitized.isEmpty {
            skills = sanitized
        } else {
            fetchSuggestedSkills(title: item.title, author: item.author)
        }
    }

    func requestSuggestedSkills(onRequestAIConsent: @escaping () -> Void) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedAuthor.isEmpty else { return }

        hasUserModifiedSkills = false
        fetchSuggestedSkills(title: trimmedTitle, author: trimmedAuthor, onRequestAIConsent: onRequestAIConsent)
    }

    func commitNewSkill() {
        switch BookFormValidator.appendSkill(newSkillText, to: skills) {
        case let .success(updated):
            skills = updated
            newSkillText = ""
            isAddingSkill = false
            validationErrorMessage = nil
            hasUserModifiedSkills = true
        case let .failure(error):
            validationErrorMessage = error.localizedDescription
        }
    }

    func removeSkill(_ skill: String) {
        skills.removeAll { $0 == skill }
        hasUserModifiedSkills = true
    }

    func setPickedPhotoData(_ rawData: Data) async {
        let normalized = await Task.detached(priority: .userInitiated) {
            BookCoverFileStore.normalizeCoverJPEG(from: rawData)
        }.value
        guard !Task.isCancelled else { return }

        if let normalized {
            customCoverJPEGData = normalized
            coverPhotoErrorMessage = nil
        } else {
            coverPhotoErrorMessage = "Selected image could not be processed. Choose another photo."
        }
    }

    func clearCustomCover() {
        customCoverJPEGData = nil
    }

    func cancelTasks() {
        searchTask?.cancel()
        suggestSkillsTask?.cancel()
    }

    func saveBook() async -> Bool {
        guard !isSaving else { return false }

        validationErrorMessage = nil
        saveErrorMessage = nil

        let validated: ValidatedBookForm
        switch BookFormValidator.validate(
            title: title,
            author: author,
            yearText: yearText,
            pagesText: pagesText,
            skills: skills
        ) {
        case let .success(form):
            validated = form
        case let .failure(error):
            validationErrorMessage = error.localizedDescription
            return false
        }

        isSaving = true
        defer { isSaving = false }

        let now = Date()
        let bookID = UUIDv7.generate(now: now)
        let currentPage = status == .read ? (validated.pageCount ?? 0) : 0
        let startedAt: Date? = status == .reading || status == .read ? now : nil
        let finishedAt: Date? = status == .read ? now : nil

        var coverUpload: BookCoverUploadMutation?
        if let customCoverJPEGData {
            let store = coverFileStore
            do {
                let fileURL = try await Task.detached(priority: .userInitiated) {
                    try store.saveCustomCover(bookID: bookID, jpegData: customCoverJPEGData)
                }.value
                if Task.isCancelled {
                    await removeCoverFile(atPath: fileURL.path)
                    return false
                }
                coverUpload = BookCoverUploadMutation(
                    userBookID: bookID,
                    localFilePath: fileURL.path
                )
            } catch {
                saveErrorMessage = "Could not save cover photo locally."
                return false
            }
        }

        let mutation = AddBookMutation(
            id: bookID,
            catalogBookID: selectedCatalogBookID,
            title: validated.title,
            author: validated.author,
            publishedYear: validated.publishedYear,
            pageCount: validated.pageCount,
            currentPage: currentPage,
            status: status,
            skills: validated.skills,
            startedAt: startedAt,
            finishedAt: finishedAt
        )

        do {
            _ = try await saveBookAction(mutation, remoteCoverURL?.absoluteString, coverUpload)
            cancelTasks()
            return true
        } catch {
            if let path = coverUpload?.localFilePath {
                await removeCoverFile(atPath: path)
            }
            if case .proRequired = error {
                return false
            }
            if !AppErrorMapper.isCancellation(error) {
                saveErrorMessage = AppErrorMapper.message(for: error, context: .addBook)
            }
            return false
        }
    }

    private func removeCoverFile(atPath path: String) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(atPath: path)
        }.value
    }

    private func fetchSuggestedSkills(title: String, author: String, onRequestAIConsent: (() -> Void)? = nil) {
        guard hasAIConsent else {
            onRequestAIConsent?()
            return
        }
        suggestSkillsTask?.cancel()
        suggestSkillsGeneration += 1
        let generation = suggestSkillsGeneration
        let action = suggestSkillsAction

        suggestSkillsTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.suggestSkillsGeneration == generation {
                    self.isSuggestingSkills = false
                }
            }

            guard !Task.isCancelled else { return }
            self.isSuggestingSkills = true
            do {
                let suggested = try await action(title, author, [])
                guard !Task.isCancelled, self.suggestSkillsGeneration == generation, !self.hasUserModifiedSkills else {
                    return
                }
                self.skills = BookFormValidator.sanitizeSuggestedSkills(suggested)
            } catch APIError.consentRequired {
                if !Task.isCancelled { onRequestAIConsent?() }
            } catch {
                return
            }
        }
    }

    #if DEBUG
        func configurePreviewState() {
            let previewItem = BookSearchItemDTO(
                catalogBookID: "01950000-0000-7000-8000-000000000991",
                isbn13: "9780143124986",
                title: "Give and Take",
                author: "Adam Grant",
                publishedYear: 2013,
                pageCount: 320,
                suggestedSkills: ["Collaboration", "Leadership", "Relationships", "Work & Culture"]
            )
            suppressedDebounceQuery = "Give and"
            searchQuery = "Give and"
            searchResults = [previewItem]
            selectSearchResult(previewItem)
        }
    #endif
}
