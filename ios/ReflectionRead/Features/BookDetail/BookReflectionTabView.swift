import ReflectionReadCore
import SwiftData
import SwiftUI

private enum ReflectionSheet: Identifiable {
    case addAction
    case editAction(LocalReflectionAction)
    case viewTheme(ReflectionTheme)

    var id: String {
        switch self {
        case .addAction: "add-action"
        case let .editAction(action): "edit-action-\(action.id)"
        case let .viewTheme(theme): "view-theme-\(theme.id)"
        }
    }
}

struct BookReflectionTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.modelContext) private var modelContext

    @Query private var reflections: [LocalReflection]
    @Query private var actions: [LocalReflectionAction]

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
    @State private var actionPendingDeletion: LocalReflectionAction?
    @State private var showDeleteActionDialog = false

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
                    if !isReadOnly && isReflectionStale {
                        refreshBanner(palette: palette)
                    }
                    structuredSections(reflection: reflection, palette: palette)
                }
            } else {
                emptyReflectionCard(palette: palette)
            }

            if !actions.isEmpty || (!isReadOnly && latestReflection != nil) {
                actionsCard(palette: palette)
                    .disabled(isReadOnly)
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case let .viewTheme(theme):
                ReflectionThemeSheetView(theme: theme)
                    .environment(\.bookPaletteOverride, bookPaletteOverride)

            case .addAction, .editAction:
                let (title, initialText, saveButtonTitle): (String, String, String) =
                    switch sheet {
                    case .addAction:
                        ("New action", "", "Add action")
                    case let .editAction(action):
                        ("Edit action", action.text, "Save changes")
                    case .viewTheme:
                        ("", "", "")
                    }
                TextEditorSheetView(
                    title: title,
                    placeholder: "Turn an insight into one concrete step...",
                    accessibilityLabel: "Action text",
                    savingAccessibilityLabel: "Saving action",
                    initialText: initialText,
                    lineLimit: 3...8,
                    saveButtonTitle: saveButtonTitle,
                    validate: ActionFormValidator.validate(text:)
                ) { text in
                    switch sheet {
                    case .addAction:
                        await addAction(text: text)
                    case let .editAction(action):
                        await editAction(action, newText: text)
                    case .viewTheme:
                        nil
                    }
                }
                .presentationDetents([.medium, .large])
                .environment(\.bookPaletteOverride, bookPaletteOverride)
            }
        }
        .onDisappear {
            generationTask?.cancel()
            generationTask = nil
        }
        .confirmationDialog(
            "Delete Action?",
            isPresented: $showDeleteActionDialog,
            titleVisibility: .visible,
            presenting: actionPendingDeletion
        ) { action in
            Button("Delete action", role: .destructive) {
                actionPendingDeletion = nil
                Task {
                    await deleteAction(action)
                }
            }
            Button("Cancel", role: .cancel) {
                actionPendingDeletion = nil
            }
        }
        .appErrorAlert($activeError, onUpgrade: onUpgradeToPro)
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
            ReflectionSectionCardView(
                title: "Personal connections",
                bodyText: text,
                systemImage: "link",
                iconColor: palette.reflectionConnectionIcon,
                cardBackground: palette.reflectionConnection
            )
        }
    }

    private func actionsCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "target")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.reflectionActionIcon)
                    .accessibilityHidden(true)

                Text("From reflection to action")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Button {
                    activeSheet = .addAction
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.reflectionActionIcon)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .opacity(isReadOnly ? 0.4 : 1)
                .accessibilityLabel("Add action")
            }

            if actions.isEmpty {
                Text("Add a concrete step you want to practice from this book.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(actions, id: \.id) { action in
                        HStack(alignment: .center, spacing: 6) {
                            Button {
                                Task {
                                    await toggleAction(action)
                                }
                            } label: {
                                Image(systemName: action.isCompleted ? "checkmark.square.fill" : "square")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(
                                        action.isCompleted ? palette.reflectionActionIcon : palette.textSecondary
                                    )
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .opacity(isReadOnly ? 0.4 : 1)
                            .accessibilityLabel(
                                action.isCompleted ? "Mark incomplete: \(action.text)" : "Mark complete: \(action.text)"
                            )

                            Text(action.text)
                                .font(AppTypography.subheadline)
                                .foregroundStyle(action.isCompleted ? palette.textSecondary : palette.textPrimary)
                                .strikethrough(action.isCompleted)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Menu {
                                Button("Edit action", systemImage: "pencil") {
                                    activeSheet = .editAction(action)
                                }
                                Button("Delete action", systemImage: "trash", role: .destructive) {
                                    actionPendingDeletion = action
                                    showDeleteActionDialog = true
                                }
                            } label: {
                                Label("Action options", systemImage: "ellipsis")
                                    .labelStyle(.iconOnly)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .opacity(isReadOnly ? 0.4 : 1)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.reflectionAction)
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
                    ? "Turn your reading notes into key takeaways, personal connections, and concrete actions."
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
        activeError = nil
        let nextCompleted = !action.isCompleted
        let now = Date()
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
            action.isCompleted = nextCompleted
            action.completedAt = nextCompleted ? now : nil
            action.updatedAt = now
            try? modelContext.save()
        }
    }

    private func addAction(text: String) async -> String? {
        let nextSortOrder = (actions.map(\.sortOrder).max() ?? -1) + 1
        let mutation = CreateBookActionMutation(
            id: UUIDv7.generate(),
            userBookID: book.id,
            reflectionID: latestReflection?.id,
            text: text,
            sortOrder: nextSortOrder
        )

        if let syncCoordinator {
            do {
                _ = try await syncCoordinator.createBookAction(mutation)
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveAction)
            }
        }

        let local = LocalReflectionAction(
            id: mutation.id,
            userBookID: mutation.userBookID,
            reflectionID: mutation.reflectionID,
            text: mutation.text,
            isUserEdited: true,
            sortOrder: mutation.sortOrder
        )
        modelContext.insert(local)
        try? modelContext.save()
        return nil
    }

    private func editAction(_ action: LocalReflectionAction, newText: String) async -> String? {
        let mutation = UpdateActionMutation(id: action.id, text: newText)
        if let syncCoordinator {
            do {
                try await syncCoordinator.updateAction(mutation)
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .saveAction)
            }
        }

        action.text = newText
        action.isUserEdited = true
        action.updatedAt = Date()
        try? modelContext.save()
        return nil
    }

    private func deleteAction(_ action: LocalReflectionAction) async {
        activeError = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteAction(actionID: action.id)
            } catch {
                guard !AppErrorMapper.isCancellation(error) else { return }
                activeError = AppErrorMapper.map(error, context: .saveAction)
                    .withRetry { await deleteAction(action) }
            }
        } else {
            action.deletedAt = Date()
            try? modelContext.save()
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
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: cardBackground)
    }
}
