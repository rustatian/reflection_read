import Foundation
import OSLog
import ReflectionReadCore
import SwiftData

extension AppSyncCoordinator {
    func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        try await runAPICall { () async throws(APIError) in
            try await self.apiClient.searchBooks(query: query, isbn: isbn, limit: limit)
        }
    }

    func suggestSkills(
        title: String,
        author: String,
        subjects: [String]
    ) async throws(APIError) -> [String] {
        guard let aiClient else {
            return []
        }
        return try await runAPICall { () async throws(APIError) in
            try await aiClient.suggestBookSkills(
                title: title,
                author: author,
                subjects: subjects
            )
        }
    }

    func transcribeVoiceNote(
        audioURL: URL,
        durationSeconds: Int,
        bookTitle: String,
        bookAuthor: String,
        preferOnDevice: Bool,
        allowCloudAI: Bool,
        beforeCloudFallback: (@MainActor @Sendable () -> VoiceTranscriptionOutcome?)? = nil
    ) async -> VoiceTranscriptionOutcome {
        let startSessionGeneration = sessionGeneration
        let router = VoiceTranscriptionRouter(
            onDeviceSpeech: speechTranscriber,
            cloudAI: aiClient
        )
        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: durationSeconds,
            bookTitle: bookTitle,
            bookAuthor: bookAuthor,
            preferOnDevice: preferOnDevice,
            allowCloudAI: allowCloudAI,
            beforeCloudFallback: beforeCloudFallback
        )
        if case .failed(.unauthenticated) = outcome, sessionGeneration == startSessionGeneration {
            await handleUnauthenticatedError()
        }
        return outcome
    }

    @discardableResult
    func scheduleNoteSummary(
        noteID: String,
        content: String,
        bookTitle: String,
        bookAuthor: String,
        onError: (@MainActor @Sendable (APIError) -> Void)? = nil
    ) -> Task<Void, Never> {
        cancelNoteSummary(noteID: noteID)

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Task {}
        }
        guard let aiClient else {
            onError?(.unavailable("AI summary service is not available."))
            return Task {}
        }

        let token = beginNoteSummary(noteID: noteID)
        let startSessionGeneration = sessionGeneration

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishNoteSummary(noteID: noteID, token: token) }

            let summary: String
            do throws(APIError) {
                summary = try await aiClient.summarizeNote(
                    SummarizeNoteInput(
                        content: trimmed,
                        bookTitle: bookTitle,
                        bookAuthor: bookAuthor
                    )
                )
            } catch .unauthenticated {
                if self.sessionGeneration == startSessionGeneration {
                    await self.handleUnauthenticatedError()
                }
                return
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                Self.logger.info("Note summary skipped: \(error.localizedDescription, privacy: .private)")
                if self.noteSummaryTokens[noteID] == token {
                    onError?(error)
                }
                return
            }

            guard !Task.isCancelled, self.noteSummaryTokens[noteID] == token else {
                return
            }

            do {
                try await self.performLocalMutation { syncEngine throws(APIError) in
                    try await syncEngine.saveNoteSummaryLocally(
                        noteID: noteID,
                        summary: summary,
                        expectedContent: content
                    )
                }
            } catch {
                Self.logger.error(
                    "Failed to store note AI summary locally: \(error.localizedDescription, privacy: .private)")
            }
        }
        inFlightNoteSummaries[noteID] = task
        return task
    }

    @discardableResult
    func generateBookReflection(userBookID: String) async throws(APIError) -> String {
        guard let aiClient else {
            throw .unavailable("AI reflection service is not available.")
        }

        let startSessionGeneration = sessionGeneration
        let prepared = try await buildReflectionInput(userBookID: userBookID)
        let result = try await runAPICall { () async throws(APIError) in
            try await aiClient.generateReflection(prepared.input)
        }

        guard sessionGeneration == startSessionGeneration else {
            throw .cancelled
        }

        return try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.saveGeneratedReflectionLocally(
                userBookID: userBookID,
                result: result,
                sourceNoteFingerprints: prepared.sourceNoteFingerprints,
                usesStructuredThemes: true
            )
        }
    }

    func generateReflectQuestion(
        userBookID: String,
        sessionExcludedQuestions: [String] = []
    ) async throws(APIError) -> ReflectQuestionResult {
        try await runSessionScopedAICall(
            prepare: { () async throws(APIError) in
                let dismissed = dismissedReflectQuestions(for: userBookID)
                return try await buildReflectQuestionInput(
                    userBookID: userBookID,
                    sessionExcludedQuestions: sessionExcludedQuestions,
                    dismissedQuestions: dismissed
                )
            },
            execute: { client, input async throws(APIError) in
                try await client.generateReflectQuestion(input)
            }
        )
    }

    func suggestActionOptions(userBookID: String) async throws(APIError) -> ActionOptionsResult {
        try await runSessionScopedAICall(
            prepare: { () async throws(APIError) in
                try await buildActionOptionsInput(userBookID: userBookID)
            },
            execute: { client, input async throws(APIError) in
                try await client.suggestActionOptions(input)
            }
        )
    }

    private func runSessionScopedAICall<Input: Sendable, Output: Sendable>(
        prepare: () async throws(APIError) -> Input,
        execute: (any AiAPIClientProtocol, Input) async throws(APIError) -> Output
    ) async throws(APIError) -> Output {
        guard let aiClient else {
            throw .unavailable("AI reflection service is not available.")
        }

        let startSessionGeneration = sessionGeneration
        let input = try await prepare()
        guard !Task.isCancelled, sessionGeneration == startSessionGeneration else {
            throw .cancelled
        }
        do throws(APIError) {
            let result = try await runAPICall { () async throws(APIError) in
                try await execute(aiClient, input)
            }
            guard !Task.isCancelled, sessionGeneration == startSessionGeneration else {
                throw .cancelled
            }
            return result
        } catch {
            guard !Task.isCancelled, sessionGeneration == startSessionGeneration else {
                throw .cancelled
            }
            throw error
        }
    }

    func askBookNotes(
        userBookID: String,
        threadID: String = UUIDv7.generate(),
        adoptLegacyMessages: Bool = false,
        question: String,
        questionMessageID: String = UUIDv7.generate(),
        questionCreatedAt: Date = Date(),
        history: [StatelessChatTurnInput] = []
    ) async throws(APIError) -> SavedAskBookNotesExchange {
        guard let aiClient else {
            throw .unavailable("Ask My Notes service is not available.")
        }

        let startSessionGeneration = sessionGeneration
        let input = try await buildAskBookNotesInput(
            userBookID: userBookID,
            question: question,
            history: history
        )
        let result = try await runAPICall { () async throws(APIError) in
            try await aiClient.askBookNotes(input)
        }

        guard !Task.isCancelled, sessionGeneration == startSessionGeneration else {
            throw .cancelled
        }

        return try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.saveAskBookNotesExchangeLocally(
                SaveAskBookNotesExchangeMutation(
                    userBookID: userBookID,
                    threadID: threadID,
                    adoptLegacyMessages: adoptLegacyMessages,
                    questionMessageID: questionMessageID,
                    question: input.question,
                    questionCreatedAt: questionCreatedAt,
                    result: result
                )
            )
        }
    }

    @discardableResult
    func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> String {
        guard let aiClient else {
            throw .unavailable("AI insights service is not available.")
        }

        let startSessionGeneration = sessionGeneration
        let input = try await buildInsightInput(period: period)
        let keyInsight = try await runAPICall { () async throws(APIError) in
            try await aiClient.generateInsight(input)
        }

        guard sessionGeneration == startSessionGeneration else {
            throw .cancelled
        }

        _ = try await performLocalMutation { syncEngine throws(APIError) in
            try await syncEngine.saveGeneratedInsightLocally(period: period, keyInsight: keyInsight)
        }
        return keyInsight
    }

    func runDetachedStorageRead<T: Sendable>(
        failureMessage: String,
        _ operation: @escaping @Sendable () throws(APIError) -> T
    ) async throws(APIError) -> T {
        let task = Task.detached(priority: .userInitiated) { () throws(APIError) -> T in
            if Task.isCancelled {
                throw .cancelled
            }
            return try operation()
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .localStorageFailed(failureMessage)
        }
    }

    private func buildReflectionInput(
        userBookID: String
    ) async throws(APIError) -> (input: GenerateReflectionInput, sourceNoteFingerprints: [String: String]) {
        let container = modelContainer
        return try await runDetachedStorageRead(
            failureMessage: "Could not read book notes for reflection."
        ) { () throws(APIError) -> (input: GenerateReflectionInput, sourceNoteFingerprints: [String: String]) in
            let context = ModelContext(container)
            let targetBookID = userBookID

            let book: LocalBook
            let notes: [LocalNote]
            let allBooks: [LocalBook]
            let allReflections: [LocalReflection]
            let bookActions: [LocalReflectionAction]
            let reflectAnswers: [LocalReflectAnswer]
            let localProfile: LocalReaderProfile?
            do {
                (book, notes) = try Self.fetchBookAndNotes(in: context, userBookID: targetBookID)
                allBooks = try context.fetch(
                    FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil })
                )
                allReflections = try context.fetch(
                    FetchDescriptor<LocalReflection>(
                        predicate: #Predicate { $0.deletedAt == nil },
                        sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
                    )
                )
                bookActions = try Self.fetchActiveActions(in: context, userBookID: targetBookID)
                reflectAnswers = try Self.fetchReflectAnswers(in: context, userBookID: targetBookID)
                localProfile = try Self.fetchLocalProfile(in: context)
            } catch let apiError as APIError {
                throw apiError
            } catch {
                throw .localStorageFailed("Could not read book notes for reflection.")
            }

            var sourceNoteFingerprints: [String: String] = [:]
            let usableNotes = notes.compactMap { note -> StatelessBookNoteInput? in
                let trimmed = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                sourceNoteFingerprints[note.id] = ReflectionThemeDiff.noteFingerprint(for: trimmed)
                return StatelessBookNoteInput(
                    id: note.id,
                    kind: note.kind,
                    content: trimmed,
                    createdAt: note.createdAt
                )
            }
            guard !usableNotes.isEmpty else {
                throw .failedPrecondition("Add at least one note before generating a reflection.")
            }

            let latestBookReflection =
                allReflections
                .filter { $0.userBookID == targetBookID && $0.status == .ready }
                .max { lhs, rhs in lhs.version < rhs.version }
            let existingThemes = ReflectionThemeDiff.buildExistingThemes(
                from: latestBookReflection,
                currentNoteFingerprints: sourceNoteFingerprints
            )

            let answerInputs = Self.buildPriorAnswerInputs(from: reflectAnswers)

            let booksByID = Dictionary(uniqueKeysWithValues: allBooks.map { ($0.id, $0) })
            var seenPriorBookIDs: Set<String> = [userBookID]
            var priorReflections: [StatelessPriorReflectionInput] = []
            for reflection in allReflections where reflection.status == .ready {
                guard priorReflections.count < 10 else { break }
                guard let summary = reflection.summaryShort?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !summary.isEmpty,
                    seenPriorBookIDs.insert(reflection.userBookID).inserted,
                    let priorBook = booksByID[reflection.userBookID]
                else {
                    continue
                }
                priorReflections.append(
                    StatelessPriorReflectionInput(
                        bookTitle: priorBook.title,
                        bookAuthor: priorBook.author,
                        summaryShort: summary
                    )
                )
            }

            let profileInput = StatelessReaderProfileInput(
                displayName: localProfile?.displayName ?? "",
                roleHeadline: localProfile?.roleHeadline ?? "",
                bio: localProfile?.bio ?? "",
                focusSkills: localProfile?.focusSkillNames ?? []
            )

            let input = GenerateReflectionInput(
                profile: profileInput,
                bookTitle: book.title,
                bookAuthor: book.author,
                bookSkills: book.skillNames,
                notes: usableNotes,
                priorReflections: priorReflections,
                existingActions: bookActions.map(\.text),
                existingThemes: existingThemes,
                reflectAnswers: answerInputs,
                skipSuggestedActions: true
            )
            return (input: input, sourceNoteFingerprints: sourceNoteFingerprints)
        }
    }

    private func buildActionOptionsInput(userBookID: String) async throws(APIError) -> SuggestActionOptionsInput {
        let container = modelContainer
        return try await runDetachedStorageRead(
            failureMessage: "Could not read book notes for action ideas."
        ) { () throws(APIError) -> SuggestActionOptionsInput in
            let context = ModelContext(container)
            let targetBookID = userBookID
            let book: LocalBook
            let notes: [LocalNote]
            let reflectAnswers: [LocalReflectAnswer]
            let bookActions: [LocalReflectionAction]
            let localProfile: LocalReaderProfile?
            do {
                (book, notes) = try Self.fetchBookAndNotes(in: context, userBookID: targetBookID)
                reflectAnswers = try Self.fetchReflectAnswers(in: context, userBookID: targetBookID)
                bookActions = try Self.fetchActiveActions(in: context, userBookID: targetBookID)
                localProfile = try Self.fetchLocalProfile(in: context)
            } catch let apiError as APIError {
                throw apiError
            } catch {
                throw .localStorageFailed("Could not read book notes for action ideas.")
            }

            let preparedContext = try Self.prepareBoundedBookContext(
                book: book,
                notes: notes,
                emptyTitleMessage: "Add a book title before asking for action ideas."
            )
            let priorAnswers = Self.buildPriorAnswerInputs(from: reflectAnswers)
            guard !preparedContext.boundedNotes.isEmpty || !priorAnswers.isEmpty else {
                throw .failedPrecondition("Add at least one note or saved answer before asking for action ideas.")
            }

            // Place confirmed actions first so they occupy the prompt window before legacy items.
            let confirmedTexts = bookActions.filter { $0.confirmationState == .confirmed }.map(\.text)
            let reviewTexts = bookActions.filter { $0.confirmationState == .needsReview }.map(\.text)
            let existingActions = ActionOptionValidator.sanitizeExistingActions(confirmedTexts + reviewTexts)

            let profileInput = ActionOptionValidator.sanitizeProfile(
                StatelessReaderProfileInput(
                    displayName: localProfile?.displayName ?? "",
                    roleHeadline: localProfile?.roleHeadline ?? "",
                    bio: localProfile?.bio ?? "",
                    focusSkills: localProfile?.focusSkillNames ?? []
                )
            )

            return SuggestActionOptionsInput(
                profile: profileInput,
                bookTitle: preparedContext.bookTitle,
                bookAuthor: preparedContext.bookAuthor,
                notes: preparedContext.boundedNotes,
                reflectAnswers: priorAnswers,
                existingActions: existingActions
            )
        }
    }

    private func buildReflectQuestionInput(
        userBookID: String,
        sessionExcludedQuestions: [String],
        dismissedQuestions: [String]
    ) async throws(APIError) -> GenerateReflectQuestionInput {
        let container = modelContainer
        return try await runDetachedStorageRead(
            failureMessage: "Could not read book notes for Reflect with me."
        ) { () throws(APIError) -> GenerateReflectQuestionInput in
            let context = ModelContext(container)
            let targetBookID = userBookID
            let book: LocalBook
            let notes: [LocalNote]
            let reflectAnswers: [LocalReflectAnswer]
            do {
                (book, notes) = try Self.fetchBookAndNotes(in: context, userBookID: targetBookID)
                reflectAnswers = try Self.fetchReflectAnswers(in: context, userBookID: targetBookID)
            } catch let apiError as APIError {
                throw apiError
            } catch {
                throw .localStorageFailed("Could not read book notes for Reflect with me.")
            }

            let preparedContext = try Self.prepareBoundedBookContext(
                book: book,
                notes: notes,
                emptyTitleMessage: "Add a book title before requesting a reflection question."
            )
            guard !preparedContext.boundedNotes.isEmpty else {
                throw .failedPrecondition("Add at least one note before requesting a reflection question.")
            }

            let priorAnswers = Self.buildPriorAnswerInputs(from: reflectAnswers)
            let previousQuestions = Self.buildPreviousQuestions(
                sessionExcluded: sessionExcludedQuestions,
                dismissed: dismissedQuestions,
                priorAnswers: reflectAnswers
            )

            return GenerateReflectQuestionInput(
                bookTitle: preparedContext.bookTitle,
                bookAuthor: preparedContext.bookAuthor,
                notes: preparedContext.boundedNotes,
                previousQuestions: previousQuestions,
                priorAnswers: priorAnswers
            )
        }
    }

    nonisolated private static func buildPriorAnswerInputs(
        from reflectAnswers: [LocalReflectAnswer]
    ) -> [StatelessReflectAnswerInput] {
        var answerInputs: [StatelessReflectAnswerInput] = []
        var seenIDs: Set<String> = []
        var totalAnswerScalars = 0

        for item in reflectAnswers {
            guard answerInputs.count < ReflectAnswerValidator.maxPriorAnswers else { break }
            let cleanID = ReflectAnswerValidator.clipScalars(
                item.id.trimmingCharacters(in: .whitespacesAndNewlines),
                limit: ReflectAnswerValidator.maxReflectAnswerIDScalars
            )
            guard !cleanID.isEmpty, seenIDs.insert(cleanID).inserted else { continue }

            let trimmedQ = item.question.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedA = item.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedQ.isEmpty, !trimmedA.isEmpty else { continue }

            let clippedQ = ReflectAnswerValidator.clipScalars(
                trimmedQ,
                limit: ReflectAnswerValidator.maxQuestionScalars
            )
            let clippedA = ReflectAnswerValidator.clipScalars(
                trimmedA,
                limit: ReflectAnswerValidator.maxAnswerScalars
            )
            let itemScalars = clippedQ.unicodeScalars.count + clippedA.unicodeScalars.count
            if totalAnswerScalars + itemScalars > ReflectAnswerValidator.maxPriorAnswerCombinedScalars {
                break
            }
            totalAnswerScalars += itemScalars
            answerInputs.append(
                StatelessReflectAnswerInput(
                    id: cleanID,
                    question: clippedQ,
                    answer: clippedA,
                    answeredAt: item.answeredAt
                )
            )
        }
        return answerInputs
    }

    nonisolated private static func buildPreviousQuestions(
        sessionExcluded: [String],
        dismissed: [String],
        priorAnswers: [LocalReflectAnswer]
    ) -> [String] {
        var result: [String] = []
        var seenNormalized: Set<String> = []
        let candidates =
            Array(sessionExcluded.reversed())
            + Array(dismissed.reversed())
            + priorAnswers.map(\.question)

        for raw in candidates {
            guard result.count < ReflectAnswerValidator.maxPreviousQuestions else { break }
            guard let sanitized = ReflectAnswerValidator.sanitizeQuestion(raw),
                seenNormalized.insert(sanitized.normalized).inserted
            else {
                continue
            }
            result.append(sanitized.clipped)
        }
        return result
    }

    nonisolated private static func fetchBookAndNotes(
        in context: ModelContext,
        userBookID: String
    ) throws -> (book: LocalBook, notes: [LocalNote]) {
        guard
            let book = try context.fetch(
                FetchDescriptor<LocalBook>(
                    predicate: #Predicate { $0.id == userBookID && $0.deletedAt == nil })
            ).first
        else {
            throw APIError.notFound("Book not found locally.")
        }
        let notes = try context.fetch(
            FetchDescriptor<LocalNote>(
                predicate: #Predicate { $0.userBookID == userBookID && $0.deletedAt == nil },
                sortBy: [SortDescriptor(\.createdAt, order: .forward)]
            )
        )
        return (book: book, notes: notes)
    }

    nonisolated private static func fetchActiveActions(
        in context: ModelContext,
        userBookID: String
    ) throws -> [LocalReflectionAction] {
        try context.fetch(
            FetchDescriptor<LocalReflectionAction>(
                predicate: #Predicate { $0.userBookID == userBookID && $0.deletedAt == nil },
                sortBy: [SortDescriptor(\.sortOrder, order: .forward)]
            )
        )
    }

    nonisolated private static func fetchLocalProfile(in context: ModelContext) throws -> LocalReaderProfile? {
        var descriptor = FetchDescriptor<LocalReaderProfile>()
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    nonisolated private static func prepareBoundedBookContext(
        book: LocalBook,
        notes: [LocalNote],
        emptyTitleMessage: String
    ) throws(APIError) -> (bookTitle: String, bookAuthor: String, boundedNotes: [StatelessBookNoteInput]) {
        let bookTitle = ReflectAnswerValidator.clipScalars(
            book.title.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: ReflectAnswerValidator.maxBookTitleScalars
        )
        guard !bookTitle.isEmpty else {
            throw .failedPrecondition(emptyTitleMessage)
        }
        let bookAuthor = ReflectAnswerValidator.clipScalars(
            book.author.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: ReflectAnswerValidator.maxBookAuthorScalars
        )
        let rawNotes = notes.map {
            StatelessBookNoteInput(
                id: $0.id,
                kind: $0.kind,
                content: $0.content,
                createdAt: $0.createdAt
            )
        }
        let boundedNotes = ReflectQuestionNoteBudget.selectBalancedNotes(rawNotes)
        return (bookTitle: bookTitle, bookAuthor: bookAuthor, boundedNotes: boundedNotes)
    }

    nonisolated private static func fetchReflectAnswers(
        in context: ModelContext,
        userBookID: String
    ) throws -> [LocalReflectAnswer] {
        try context.fetch(
            FetchDescriptor<LocalReflectAnswer>(
                predicate: #Predicate { $0.userBookID == userBookID && $0.deletedAt == nil },
                sortBy: [SortDescriptor(\.answeredAt, order: .reverse)]
            )
        )
    }

    private func buildAskBookNotesInput(
        userBookID: String,
        question: String,
        history: [StatelessChatTurnInput]
    ) async throws(APIError) -> AskBookNotesInput {
        let validQuestion: String
        switch AskMyNotesValidation.validateQuestion(question) {
        case let .success(clean):
            validQuestion = clean
        case let .failure(validationError):
            throw .invalidArgument(validationError.localizedDescription)
        }

        let container = modelContainer
        return try await runDetachedStorageRead(
            failureMessage: "Could not read book notes."
        ) { () throws(APIError) -> AskBookNotesInput in
            let context = ModelContext(container)
            let targetBookID = userBookID
            let book: LocalBook
            let notes: [LocalNote]
            do {
                (book, notes) = try Self.fetchBookAndNotes(in: context, userBookID: targetBookID)
            } catch let apiError as APIError {
                throw apiError
            } catch {
                throw .localStorageFailed("Could not read book notes.")
            }

            let noteInputs = notes.map {
                AskBookNoteInput(
                    id: $0.id,
                    kind: $0.kind,
                    content: $0.content,
                    createdAt: $0.createdAt
                )
            }
            let boundedNotes = AskMyNotesValidation.selectNotesWithinBudget(noteInputs)
            guard !boundedNotes.isEmpty else {
                throw .failedPrecondition("Add at least one note before asking questions.")
            }

            return AskBookNotesInput(
                bookTitle: book.title,
                bookAuthor: book.author,
                question: validQuestion,
                notes: boundedNotes,
                history: AskMyNotesValidation.normalizeHistory(history)
            )
        }
    }

    private func buildInsightInput(period: InsightsPeriodValue) async throws(APIError) -> GenerateInsightInput {
        let container = modelContainer
        let now = Date()
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: now)

        return try await runDetachedStorageRead(
            failureMessage: "Could not read local reading data for insights."
        ) { () throws(APIError) -> GenerateInsightInput in
            let context = ModelContext(container)
            let books: [LocalBook]
            let actions: [LocalReflectionAction]
            let reflections: [LocalReflection]
            let localProfile: LocalReaderProfile?
            do {
                books = try context.fetch(FetchDescriptor<LocalBook>(predicate: #Predicate { $0.deletedAt == nil }))
                actions = try context.fetch(
                    FetchDescriptor<LocalReflectionAction>(predicate: #Predicate { $0.deletedAt == nil }))
                reflections = try context.fetch(
                    FetchDescriptor<LocalReflection>(
                        predicate: #Predicate { $0.deletedAt == nil },
                        sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
                    )
                )
                localProfile = try Self.fetchLocalProfile(in: context)
            } catch {
                throw .localStorageFailed("Could not read local reading data for insights.")
            }

            let overview = InsightsLocalCalculator.compute(
                books: books,
                actions: actions,
                snapshot: nil,
                period: period,
                year: currentYear,
                now: now,
                calendar: calendar
            )

            let booksByID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
            let recentBooks =
                books
                .filter { $0.status == .read || $0.status == .reading }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(10)
                .map { "\($0.title) by \($0.author)" }

            var seenBookIDs: Set<String> = []
            var periodReflections: [StatelessPriorReflectionInput] = []
            for reflection in reflections where reflection.status == .ready {
                guard periodReflections.count < 10 else { break }
                let reflDate = reflection.generatedAt ?? reflection.updatedAt
                let inPeriod: Bool =
                    switch period {
                    case .all, .unspecified:
                        true
                    case .threeMonths:
                        (calendar.date(byAdding: .month, value: -3, to: now)).map { reflDate >= $0 } ?? true
                    case .year:
                        calendar.component(.year, from: reflDate) == currentYear
                    }
                guard inPeriod,
                    let summary = reflection.summaryShort?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !summary.isEmpty,
                    seenBookIDs.insert(reflection.userBookID).inserted,
                    let book = booksByID[reflection.userBookID]
                else {
                    continue
                }
                periodReflections.append(
                    StatelessPriorReflectionInput(
                        bookTitle: book.title,
                        bookAuthor: book.author,
                        summaryShort: summary
                    )
                )
            }

            guard !periodReflections.isEmpty || !recentBooks.isEmpty else {
                throw .failedPrecondition("Add books and generate at least one reflection in this period first.")
            }

            return GenerateInsightInput(
                period: period,
                roleHeadline: localProfile?.roleHeadline ?? "",
                focusSkills: localProfile?.focusSkillNames ?? [],
                booksRead: Int32(overview.totals.books),
                pagesRead: Int32(overview.totals.pages),
                actionsCompleted: Int32(overview.totals.actionsCompleted),
                themes: overview.themes.prefix(5).map {
                    StatelessThemeShareInput(
                        name: $0.name,
                        percentage: Int32($0.percentage),
                        bookCount: Int32($0.bookCount)
                    )
                },
                recentBooks: recentBooks,
                reflections: periodReflections
            )
        }
    }
}
