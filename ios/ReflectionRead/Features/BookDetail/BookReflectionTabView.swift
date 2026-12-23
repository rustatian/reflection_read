import ReflectionReadCore
import SwiftData
import SwiftUI

private enum ReflectionSheet: Identifiable {
    case actionEditor(ActionEditorSession)
    case actionPossibilities(ActionPossibilitiesSession)
    case viewTheme(ReflectionTheme)
    case reflectWithMe(ReflectWithMeSession)
    case myAnswers(highlightedAnswerID: String?)

    var id: String {
        switch self {
        case let .actionEditor(session):
            switch session.mode {
            case .create: "add-action"
            case let .edit(actionID): "edit-action-\(actionID)"
            }
        case .actionPossibilities: "action-possibilities"
        case let .viewTheme(theme): "view-theme-\(theme.id)"
        case .reflectWithMe: "reflect-with-me"
        case let .myAnswers(answerID): "my-answers-\(answerID ?? "all")"
        }
    }
}

private enum PendingReflectionSheetAction {
    case requestAIConsent
    case upgradeToPro(String?)
    case openActionEditor(initialText: String)
}

struct BookReflectionTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.modelContext) private var modelContext

    @Query private var reflections: [LocalReflection]
    @Query private var actions: [LocalReflectionAction]
    @Query private var reflectAnswers: [LocalReflectAnswer]

    let book: LocalBook
    let bookNotes: [LocalNote]
    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void

    @State private var isGenerating = false
    @State private var generationTask: Task<Void, Never>?
    @State private var activeError: AppErrorPresentation?
    @State private var activeSheet: ReflectionSheet?
    @State private var pendingSheetAction: PendingReflectionSheetAction?
    @State private var actionPendingDeletion: LocalReflectionAction?

    init(
        book: LocalBook,
        bookNotes: [LocalNote],
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void = { _ in }
    ) {
        self.book = book
        self.bookNotes = bookNotes
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro

        let targetBookID = book.id
        _reflections = Query(
            filter: #Predicate<LocalReflection> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalReflection.version, order: .reverse)]
        )
        _actions = Query(
            filter: #Predicate<LocalReflectionAction> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalReflectionAction.sortOrder, order: .forward)]
        )
        _reflectAnswers = Query(
            filter: #Predicate<LocalReflectAnswer> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalReflectAnswer.answeredAt, order: .reverse)]
        )
    }

    private var canSuggestPossibilities: Bool {
        !isReadOnly && (hasUsableNotes || !reflectAnswers.isEmpty)
    }

    private var confirmedActions: [LocalReflectionAction] {
        actions.filter { $0.confirmationState == .confirmed }
    }

    private var reviewActions: [LocalReflectionAction] {
        actions.filter { $0.confirmationState == .needsReview }
    }

    private var canReflectWithMe: Bool {
        !isReadOnly && hasUsableNotes
    }

    private var shouldShowReflectWithMeSection: Bool {
        canReflectWithMe || !reflectAnswers.isEmpty
    }

    private var hasReadyReflection: Bool {
        !isGenerating && (latestReflection?.status == .ready || latestReflection?.status == .unspecified)
    }

    private var latestReflection: LocalReflection? {
        reflections.first
    }

    private var hasUsableNotes: Bool {
        bookNotes.contains { note in
            note.deletedAt == nil && note.hasContent
        }
    }

    private var isReflectionStale: Bool {
        guard let latestReflection, latestReflection.status == .ready else { return false }
        if latestReflection.stale { return true }

        guard let generatedAt = latestReflection.generatedAt else { return false }
        return bookNotes.contains { note in
            note.deletedAt == nil
                && note.hasContent
                && note.effectiveContentUpdatedAt > generatedAt
        }
    }

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 14) {
            if isReadOnly && latestReflection?.status != .ready && latestReflection?.status != .unspecified {
                Text("No reflection saved on this device.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
            } else if isGenerating {
                generatingCard(palette: palette)
            } else if let reflection = latestReflection {
                switch reflection.status {
                case .queued, .processing:
                    generatingCard(palette: palette)

                case .failed:
                    failedCard(palette: palette)

                case .ready, .unspecified:
                    if !isReadOnly && hasUsableNotes && isReflectionStale {
                        refreshBanner(palette: palette)
                    }
                    structuredSections(reflection: reflection, palette: palette)
                }
            } else {
                emptyReflectionCard(palette: palette)
            }

            if !hasReadyReflection && shouldShowReflectWithMeSection {
                ReflectWithMeSectionView(
                    canReflect: canReflectWithMe,
                    hasSavedAnswers: !reflectAnswers.isEmpty,
                    onStartReflect: openReflectWithMe,
                    onOpenMyAnswers: { activeSheet = .myAnswers(highlightedAnswerID: nil) }
                )
            }

            if !actions.isEmpty || !isReadOnly {
                BookActionsSectionView(
                    confirmedActions: confirmedActions,
                    reviewActions: reviewActions,
                    isReadOnly: isReadOnly,
                    canSuggestPossibilities: canSuggestPossibilities,
                    onToggle: { action in
                        Task {
                            await toggleAction(action)
                        }
                    },
                    onConfirm: { action in
                        Task {
                            await confirmAction(action)
                        }
                    },
                    onEdit: { action in
                        openActionEditor(action: action)
                    },
                    onDelete: { action in
                        actionPendingDeletion = action
                    },
                    onAddAction: { openActionEditor() },
                    onShowPossibilities: openActionPossibilities
                )
            }
        }
        .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
            Group {
                switch sheet {
                case let .viewTheme(theme):
                    ReflectionThemeSheetView(theme: theme)
                case let .reflectWithMe(session):
                    ReflectWithMeSheetView(
                        session: session,
                        hasAIConsent: hasAIConsent
                    )
                case let .myAnswers(highlightedAnswerID):
                    MyAnswersSheetView(
                        bookID: book.id,
                        bookTitle: book.title,
                        highlightedAnswerID: highlightedAnswerID,
                        syncCoordinator: syncCoordinator
                    )
                case let .actionEditor(session):
                    ActionEditorSheetView(
                        session: session,
                        hasAIConsent: hasAIConsent
                    )
                case let .actionPossibilities(session):
                    ActionPossibilitiesSheetView(
                        session: session,
                        hasAIConsent: hasAIConsent,
                        onSelectIdea: { idea in
                            queueSheetAction(.openActionEditor(initialText: idea))
                        }
                    )
                }
            }
            .environment(\.bookPaletteOverride, bookPaletteOverride)
        }
        .onDisappear {
            generationTask?.cancel()
            generationTask = nil
        }
        .confirmationDialog(
            "Delete action?",
            item: $actionPendingDeletion,
            titleVisibility: .visible
        ) { action in
            Button("Delete action", role: .destructive) {
                Task {
                    await deleteAction(action)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the action from your book.")
        }
        .appErrorAlert($activeError, onUpgrade: onUpgradeToPro)
    }

    private func openActionEditor(action: LocalReflectionAction? = nil, initialText: String = "") {
        guard !isReadOnly else { return }
        let nextSortOrder = (actions.map(\.sortOrder).max() ?? -1) + 1
        let session = ActionEditorSession(
            bookID: book.id,
            bookTitle: book.title,
            bookAuthor: book.author,
            mode: action.map { .edit(actionID: $0.id) } ?? .create,
            initialText: action?.text ?? initialText,
            reflectionID: action?.reflectionID ?? latestReflection?.id,
            nextSortOrder: action?.sortOrder ?? nextSortOrder,
            syncCoordinator: syncCoordinator,
            onRequestAIConsent: { queueSheetAction(.requestAIConsent) },
            onUpgradeToPro: { message in queueSheetAction(.upgradeToPro(message)) }
        )
        activeSheet = .actionEditor(session)
    }

    private func openActionPossibilities() {
        guard canSuggestPossibilities else { return }
        if !hasAIConsent {
            onRequestAIConsent()
            return
        }
        let session = ActionPossibilitiesSession(
            bookID: book.id,
            bookTitle: book.title,
            syncCoordinator: syncCoordinator,
            onRequestAIConsent: { queueSheetAction(.requestAIConsent) },
            onUpgradeToPro: { message in queueSheetAction(.upgradeToPro(message)) }
        )
        activeSheet = .actionPossibilities(session)
    }

    private func openReflectWithMe() {
        guard canReflectWithMe else { return }
        if !hasAIConsent {
            onRequestAIConsent()
            return
        }
        let session = ReflectWithMeSession(
            bookID: book.id,
            bookTitle: book.title,
            bookAuthor: book.author,
            syncCoordinator: syncCoordinator,
            onRequestAIConsent: { queueSheetAction(.requestAIConsent) },
            onUpgradeToPro: { message in queueSheetAction(.upgradeToPro(message)) }
        )
        activeSheet = .reflectWithMe(session)
    }

    private func queueSheetAction(_ action: PendingReflectionSheetAction) {
        pendingSheetAction = action
        activeSheet = nil
    }

    private func handleSheetDismiss() {
        guard let action = pendingSheetAction else { return }
        pendingSheetAction = nil
        switch action {
        case .requestAIConsent:
            onRequestAIConsent()
        case let .upgradeToPro(message):
            onUpgradeToPro(message)
        case let .openActionEditor(initialText):
            openActionEditor(initialText: initialText)
        }
    }

    @ViewBuilder
    private func structuredSections(reflection: LocalReflection, palette: AppPalette) -> some View {
        if reflection.usesStructuredThemes {
            ReflectionThemesCardView(
                themes: reflection.themes,
                hasUsableNotes: hasUsableNotes,
                onSelectTheme: { activeSheet = .viewTheme($0) }
            )
        } else if let text = reflection.whatStayed, !text.isEmpty {
            ReflectionSectionCardView(
                title: "What stayed with you",
                bodyText: text,
                systemImage: "heart",
                iconColor: palette.reflectionStayIcon,
                cardBackground: palette.reflectionStay
            )
        }

        if shouldShowReflectWithMeSection {
            ReflectWithMeSectionView(
                canReflect: canReflectWithMe,
                hasSavedAnswers: !reflectAnswers.isEmpty,
                onStartReflect: openReflectWithMe,
                onOpenMyAnswers: { activeSheet = .myAnswers(highlightedAnswerID: nil) }
            )
        }

        if let text = reflection.whereStuck, !text.isEmpty {
            ReflectionSectionCardView(
                title: "Where you felt stuck",
                bodyText: text,
                systemImage: "questionmark.circle",
                iconColor: palette.reflectionStuckIcon,
                cardBackground: palette.reflectionStuck
            )
        }

        if let text = reflection.ahaMoments, !text.isEmpty {
            ReflectionSectionCardView(
                title: "Aha moments",
                bodyText: text,
                systemImage: "lightbulb",
                iconColor: palette.reflectionAhaIcon,
                cardBackground: palette.reflectionAha
            )
        }

        if let text = reflection.personalConnections, !text.isEmpty {
            let linkedAnswerID = reflection.personalConnectionsAnswerID.flatMap { answerID in
                reflectAnswers.contains(where: { $0.id == answerID }) ? answerID : nil
            }
            ReflectionSectionCardView(
                title: "Personal connections",
                bodyText: text,
                systemImage: "link",
                iconColor: palette.reflectionConnectionIcon,
                cardBackground: palette.reflectionConnection,
                linkTitle: linkedAnswerID == nil ? nil : "View my answer",
                onTapLink: linkedAnswerID.map { answerID in
                    { activeSheet = .myAnswers(highlightedAnswerID: answerID) }
                }
            )
        }
    }

    private func refreshBanner(palette: AppPalette) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(latestReflection?.usesStructuredThemes == true ? "Notes changed" : "New notes added")
                    .font(.system(.subheadline, design: .default, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(
                    latestReflection?.usesStructuredThemes == true
                        ? "Refresh reflection to update affected topics."
                        : "Refresh reflection to include your latest thoughts."
                )
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textSecondary)
            }

            Spacer()

            Button(action: startReflectionGeneration) {
                Text("Refresh")
                    .font(.system(.footnote, design: .default, weight: .semibold))
            }
            .buttonStyle(AccentCapsuleButtonStyle(horizontalPadding: 14, minHeight: 44))
        }
        .padding(14)
        .editorialCard(cornerRadius: 16)
    }

    private func generatingCard(palette: AppPalette) -> some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(palette.reflectionStayIcon)
            VStack(alignment: .leading, spacing: 3) {
                Text("Generating your reflection")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
                Text("Reviewing your notes and personal reading themes. This usually takes a few seconds.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.reflectionStay)
    }

    private func failedCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                hasAIConsent ? "Could Not Generate Reflection" : "AI Reflections Are Paused",
                systemImage: hasAIConsent ? "exclamationmark.triangle.fill" : "sparkles"
            )
            .font(AppTypography.cardTitle)
            .foregroundStyle(hasAIConsent ? palette.destructive : palette.accentText)
            Text(
                hasAIConsent
                    ? "The AI service could not generate your book reflection. Your notes stay saved on this device."
                    : "Turn on Cloud AI to generate structured reflections from your reading notes."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            Button(hasAIConsent ? "Try Again" : "Enable AI reflection", action: startReflectionGeneration)
                .buttonStyle(PrimaryButtonStyle())
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func emptyReflectionCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.headline)
                    .foregroundStyle(palette.reflectionStayIcon)
                    .accessibilityHidden(true)

                Text("Structured AI Reflection")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            Text(
                hasUsableNotes
                    ? "Turn your reading notes into key takeaways and personal connections."
                    : "Record a voice thought or write a text note on the Notes tab first to generate a reflection."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            if !hasAIConsent {
                Button("Enable AI reflection") {
                    onRequestAIConsent()
                }
                .buttonStyle(PrimaryButtonStyle())
            } else if hasUsableNotes {
                Button("Generate reflection", action: startReflectionGeneration)
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.reflectionStay)
    }

    private func startReflectionGeneration() {
        guard !isGenerating else { return }
        if !hasAIConsent {
            onRequestAIConsent()
            return
        }
        guard let syncCoordinator else { return }

        generationTask?.cancel()
        activeError = nil
        isGenerating = true
        generationTask = Task {
            await runReflectionGeneration(using: syncCoordinator)
        }
    }

    private func runReflectionGeneration(using syncCoordinator: AppSyncCoordinator) async {
        defer {
            isGenerating = false
            generationTask = nil
        }
        do {
            _ = try await syncCoordinator.generateBookReflection(userBookID: book.id)
        } catch APIError.consentRequired {
            guard !Task.isCancelled else { return }
            onRequestAIConsent()
        } catch {
            guard !Task.isCancelled, !AppErrorMapper.isCancellation(error) else { return }
            if error.isMonthlyQuotaExceeded {
                onUpgradeToPro(AppErrorMapper.message(for: error, context: .generateReflection))
            } else {
                activeError = AppErrorMapper.map(error, context: .generateReflection)
                    .withRetry { startReflectionGeneration() }
            }
        }
    }

    private func toggleAction(_ action: LocalReflectionAction) async {
        guard !isReadOnly else { return }
        activeError = nil
        let nextCompleted = !action.isCompleted
        let now = Date.now
        let mutation = UpdateActionMutation(
            id: action.id,
            isCompleted: nextCompleted,
            completedAt: nextCompleted ? .set(now) : .clear
        )

        if let syncCoordinator {
            do {
                try await syncCoordinator.updateAction(mutation)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .saveAction)
                    .withRetry { await toggleAction(action) }
            }
        } else {
            let previousCompleted = action.isCompleted
            let previousCompletedAt = action.completedAt
            let previousUpdatedAt = action.updatedAt
            let previousConfirmationRaw = action.confirmationStateRaw
            action.isCompleted = nextCompleted
            action.completedAt = nextCompleted ? now : nil
            if nextCompleted {
                action.confirmationState = .confirmed
            }
            action.updatedAt = now
            do {
                try modelContext.save()
            } catch {
                action.isCompleted = previousCompleted
                action.completedAt = previousCompletedAt
                action.updatedAt = previousUpdatedAt
                action.confirmationStateRaw = previousConfirmationRaw
                activeError = AppErrorMapper.map(error, context: .saveAction)
            }
        }
    }

    private func confirmAction(_ action: LocalReflectionAction) async {
        guard !isReadOnly else { return }
        activeError = nil
        let mutation = UpdateActionMutation(id: action.id, confirmationState: .confirmed)
        if let syncCoordinator {
            do {
                try await syncCoordinator.updateAction(mutation)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .saveAction)
                    .withRetry { await confirmAction(action) }
            }
        } else {
            let previousConfirmationRaw = action.confirmationStateRaw
            let previousUpdatedAt = action.updatedAt
            action.confirmationState = .confirmed
            action.updatedAt = .now
            do {
                try modelContext.save()
            } catch {
                action.confirmationStateRaw = previousConfirmationRaw
                action.updatedAt = previousUpdatedAt
                activeError = AppErrorMapper.map(error, context: .saveAction)
            }
        }
    }

    private func deleteAction(_ action: LocalReflectionAction) async {
        guard !isReadOnly else { return }
        activeError = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteAction(actionID: action.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .deleteAction)
                    .withRetry { await deleteAction(action) }
            }
        } else {
            let previousDeletedAt = action.deletedAt
            let previousUpdatedAt = action.updatedAt
            let now = Date.now
            action.deletedAt = now
            action.updatedAt = now
            do {
                try modelContext.save()
            } catch {
                action.deletedAt = previousDeletedAt
                action.updatedAt = previousUpdatedAt
                activeError = AppErrorMapper.map(error, context: .deleteAction)
            }
        }
    }
}

private struct ReflectionSectionCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    let title: String
    let bodyText: String
    let systemImage: String
    let iconColor: Color
    let cardBackground: Color
    var linkTitle: String?
    var onTapLink: (() -> Void)?

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 24, height: 24)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Text(bodyText)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let linkTitle, let onTapLink {
                    Button(action: onTapLink) {
                        HStack(spacing: 4) {
                            Text(linkTitle)
                                .font(.system(.footnote, design: .default, weight: .semibold))
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.accentText)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: cardBackground)
    }
}
