import ReflectionReadCore
import SwiftData
import SwiftUI

struct BookDetailView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    @Query private var bookNotes: [LocalNote]

    let book: LocalBook
    let syncCoordinator: AppSyncCoordinator?
    let hasAIConsent: Bool
    let onRequestAIConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void
    let onUpdateProgress: () -> Void

    @State private var selectedTab: BookDetailTab
    @State private var selectedFilter: BookNotesFilter = .allTime
    @State private var recorder: VoiceRecorderController
    @State private var audioPlayer: VoiceAudioPlayerController
    @State private var showNewTextNoteSheet = false
    @State private var editingNote: LocalNote?
    @State private var notePendingDeletion: LocalNote?
    @State private var errorMessage: String?

    init(
        book: LocalBook,
        syncCoordinator: AppSyncCoordinator?,
        hasAIConsent: Bool,
        initialTab: BookDetailTab = .notes,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void = { _ in },
        onUpdateProgress: @escaping () -> Void
    ) {
        self.book = book
        self.syncCoordinator = syncCoordinator
        self.hasAIConsent = hasAIConsent
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
        self.onUpdateProgress = onUpdateProgress
        _selectedTab = State(initialValue: initialTab)

        let targetBookID = book.id
        _bookNotes = Query(
            filter: #Predicate<LocalNote> { $0.userBookID == targetBookID && $0.deletedAt == nil },
            sort: [SortDescriptor(\LocalNote.createdAt, order: .reverse)]
        )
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

    private var shouldPollTranscription: Bool {
        hasAIConsent && bookNotes.contains { note in
            note.kind == .voice && note.transcriptionStatus == .processing
        }
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                bookHeader(palette: palette)
                segmentedToggle(palette: palette)

                if let activeError = errorMessage ?? recorder.errorMessage ?? audioPlayer.errorMessage {
                    Text(activeError)
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }

                switch selectedTab {
                case .notes:
                    notesSection(palette: palette)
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
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .refreshable {
            await syncCoordinator?.syncNow(ignoreBackoff: true)
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Write text note", systemImage: "square.and.pencil") {
                        audioPlayer.stop()
                        showNewTextNoteSheet = true
                    }
                    Button("Update progress", systemImage: "slider.horizontal.3", action: onUpdateProgress)
                    if syncCoordinator != nil {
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
            }
        }
        .safeAreaBar(edge: .bottom) {
            if selectedTab == .notes {
                VoiceRecorderDockView(
                    isRecording: recorder.isRecording,
                    elapsedSeconds: recorder.elapsedSeconds,
                    liveWaveform: recorder.liveWaveform,
                    onStartRecording: {
                        audioPlayer.stop()
                        errorMessage = nil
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
                        audioPlayer.stop()
                        showNewTextNoteSheet = true
                    }
                )
                .padding(.top, 6)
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
            audioPlayer.stop()
            recorder.onAutoFinalize = nil
            if recorder.isRecording, let completed = recorder.stopAndFinalize() {
                Task {
                    await persistVoiceRecording(completed)
                }
            } else {
                recorder.cancelRecording()
            }
        }
        .task(id: shouldPollTranscription) {
            guard shouldPollTranscription, let syncCoordinator else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                await syncCoordinator.syncNow(ignoreBackoff: false)
            }
        }
        .sheet(isPresented: $showNewTextNoteSheet) {
            NoteEditorSheetView(
                title: "New thought",
                saveButtonTitle: "Save thought"
            ) { content in
                await createTextNote(content: content)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $editingNote) { note in
            NoteEditorSheetView(
                title: note.kind == .voice ? "Edit transcript" : "Edit thought",
                initialContent: note.content,
                saveButtonTitle: "Save changes"
            ) { updatedContent in
                await updateNote(note, content: updatedContent)
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Delete Note?",
            isPresented: Binding(
                get: { notePendingDeletion != nil },
                set: { if !$0 { notePendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete note", role: .destructive) {
                if let note = notePendingDeletion {
                    notePendingDeletion = nil
                    Task {
                        await deleteNote(note)
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                notePendingDeletion = nil
            }
        } message: {
            Text("This removes the note and any local voice recording from your device.")
        }
    }

    private func bookHeader(palette: AppPalette) -> some View {
        HStack(alignment: .top, spacing: 14) {
            BookCoverView(
                title: book.title,
                author: book.author,
                localPath: book.customCoverLocalPath,
                remoteURL: book.coverURL,
                width: 68,
                height: 98,
                cornerRadius: 8
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(book.title)
                    .font(AppTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(2)

                Text(book.author)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)

                if !book.skillNames.isEmpty {
                    FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(book.skillNames, id: \.self) { skill in
                            SkillChipView(title: skill)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func segmentedToggle(palette: AppPalette) -> some View {
        HStack(spacing: 4) {
            segmentButton(
                tab: .notes,
                title: bookNotes.isEmpty ? "Notes" : "Notes (\(bookNotes.count))",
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
        .padding(4)
        .background {
            Capsule()
                .fill(palette.surfaceSecondary)
                .stroke(palette.border.opacity(0.8), lineWidth: 1)
        }
    }

    private func segmentButton(
        tab: BookDetailTab,
        title: String,
        systemImage: String?,
        palette: AppPalette
    ) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
            if tab != .notes {
                audioPlayer.stop()
                if recorder.isRecording, let completed = recorder.stopAndFinalize() {
                    Task {
                        await persistVoiceRecording(completed)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(.subheadline, design: .default, weight: .semibold))
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
            .background {
                if isSelected {
                    Capsule()
                        .fill(palette.accentGradient)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func notesSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("My notes (\(filteredNotes.count))")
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

            if filteredNotes.isEmpty {
                emptyNotesCard(palette: palette)
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(filteredNotes, id: \.id) { note in
                        let isThisNoteActive = audioPlayer.playingNoteID == note.id
                        BookNoteCardView(
                            note: note,
                            isPlaying: isThisNoteActive && audioPlayer.isPlaying,
                            isLoadingAudio: audioPlayer.loadingNoteID == note.id,
                            playbackProgress: isThisNoteActive ? audioPlayer.progress : 0,
                            currentPlaybackTime: isThisNoteActive ? audioPlayer.currentTime : 0,
                            hasAIConsent: hasAIConsent,
                            onTogglePlayback: {
                                Task {
                                    await audioPlayer.togglePlayback(
                                        noteID: note.id,
                                        localAudioPath: note.localAudioPath
                                    )
                                }
                            },
                            onSeek: { fraction in
                                audioPlayer.seek(noteID: note.id, fraction: fraction)
                            },
                            onEdit: {
                                editingNote = note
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
                            onDelete: {
                                notePendingDeletion = note
                            }
                        )
                    }
                }
            }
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

            Text(bookNotes.isEmpty
                ? "Tap Record a thought below to save a voice note offline, or tap the pencil icon to write a text note."
                : "Switch the filter above to see all notes for this book.")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18)
    }

    private func createTextNote(content: String) async -> String? {
        errorMessage = nil
        let now = Date()
        let mutation = CreateTextNoteMutation(
            id: UUIDv7.generate(now: now),
            userBookID: book.id,
            content: content,
            createdAt: now
        )

        if let syncCoordinator {
            do {
                _ = try await syncCoordinator.createTextNote(mutation)
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        let localNote = LocalNote(
            id: mutation.id,
            userBookID: mutation.userBookID,
            kind: .text,
            content: mutation.content,
            transcriptionStatus: .ready,
            createdAt: mutation.createdAt,
            updatedAt: now
        )
        modelContext.insert(localNote)
        book.notesCount = bookNotes.count + 1
        try? modelContext.save()
        return nil
    }

    private func persistVoiceRecording(_ completed: CompletedVoiceRecording) async {
        errorMessage = nil

        let mutation = VoiceNoteUploadMutation(
            id: completed.noteID,
            userBookID: book.id,
            localAudioPath: completed.fileURL.path,
            audioDurationSec: completed.durationSec,
            audioSizeBytes: completed.sizeBytes,
            waveformPeaks: completed.waveformPeaks,
            createdAt: completed.createdAt,
            transcribeIdempotencyKey: UUIDv7.generate(now: completed.createdAt)
        )

        if let syncCoordinator {
            let shouldAttemptImmediateTranscription = preferOnDeviceSpeech || hasAIConsent
            do {
                if shouldAttemptImmediateTranscription {
                    // Persist LocalNote and a deferred upload entry immediately so audio is visible and safe if the app closes.
                    _ = try await syncCoordinator.stageVoiceNote(mutation, deferUploadFor: 90)
                } else {
                    _ = try await syncCoordinator.createVoiceNote(mutation)
                    return
                }
            } catch {
                try? FileManager.default.removeItem(at: completed.fileURL)
                errorMessage = error.localizedDescription
                return
            }

            let outcome = await syncCoordinator.transcribeVoiceNote(
                audioURL: completed.fileURL,
                durationSeconds: completed.durationSec,
                bookTitle: book.title,
                bookAuthor: book.author,
                preferOnDevice: preferOnDeviceSpeech,
                allowCloudAI: hasAIConsent
            )
            switch outcome {
            case let .transcribed(text, _):
                do {
                    try await syncCoordinator.updateNote(noteID: mutation.id, content: text)
                } catch {
                    errorMessage = error.localizedDescription
                }
            case .deferredToOutbox, .localOnlyNoCloud:
                try? await syncCoordinator.releaseDeferredVoiceUpload(noteID: mutation.id)
            case let .failed(apiError):
                if apiError == .consentRequired {
                    try? await syncCoordinator.releaseDeferredVoiceUpload(noteID: mutation.id)
                    onRequestAIConsent()
                } else if apiError.isMonthlyQuotaExceeded {
                    try? await syncCoordinator.releaseDeferredVoiceUpload(
                        noteID: mutation.id,
                        failureMessage: apiError.localizedDescription
                    )
                    onUpgradeToPro(apiError.localizedDescription)
                } else {
                    try? await syncCoordinator.releaseDeferredVoiceUpload(
                        noteID: mutation.id,
                        failureMessage: apiError.localizedDescription
                    )
                    errorMessage = apiError.localizedDescription
                }
            }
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
            transcriptionStatus: preferOnDeviceSpeech ? .processing : .pendingUpload,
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
            if !trimmed.isEmpty {
                localNote.content = trimmed
                localNote.transcriptionStatus = .ready
                localNote.transcriptionError = nil
            } else {
                localNote.transcriptionStatus = .pendingUpload
            }
            localNote.updatedAt = Date()
            try? modelContext.save()
        }
    }

    private func updateNote(_ note: LocalNote, content: String) async -> String? {
        errorMessage = nil
        if let syncCoordinator {
            do {
                try await syncCoordinator.updateNote(noteID: note.id, content: content)
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        note.content = content
        if note.kind == .voice {
            note.transcriptionStatus = .ready
            note.transcriptionError = nil
        }
        note.updatedAt = Date()
        try? modelContext.save()
        return nil
    }

    private func retryTranscription(_ note: LocalNote) async {
        errorMessage = nil

        if let localPath = note.localAudioPath, FileManager.default.fileExists(atPath: localPath) {
            let fileURL = URL(fileURLWithPath: localPath)
            if let syncCoordinator {
                let outcome = await syncCoordinator.transcribeVoiceNote(
                    audioURL: fileURL,
                    durationSeconds: note.audioDurationSec ?? 1,
                    bookTitle: book.title,
                    bookAuthor: book.author,
                    preferOnDevice: preferOnDeviceSpeech,
                    allowCloudAI: hasAIConsent
                )
                switch outcome {
                case let .transcribed(text, _):
                    if let updateErr = await updateNote(note, content: text) {
                        errorMessage = updateErr
                    }
                    return
                case .localOnlyNoCloud:
                    onRequestAIConsent()
                    return
                case let .failed(apiError):
                    if apiError == .consentRequired {
                        onRequestAIConsent()
                    } else if apiError.isMonthlyQuotaExceeded {
                        onUpgradeToPro(apiError.localizedDescription)
                    } else {
                        errorMessage = apiError.localizedDescription
                    }
                    return
                case .deferredToOutbox:
                    break
                }
            } else if preferOnDeviceSpeech {
                let transcript = try? await AppleSpeechAnalyzerTranscriber.shared.transcribeFile(
                    at: fileURL,
                    contextualTerms: [book.title, book.author]
                )
                let trimmed = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.isEmpty {
                    _ = await updateNote(note, content: trimmed)
                    return
                }
            }
        }

        guard hasAIConsent else {
            onRequestAIConsent()
            return
        }
        if let syncCoordinator {
            do {
                try await syncCoordinator.retryVoiceTranscription(noteID: note.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            note.transcriptionStatus = .processing
            note.transcriptionError = nil
            try? modelContext.save()
        }
    }

    private func deleteNote(_ note: LocalNote) async {
        if audioPlayer.playingNoteID == note.id {
            audioPlayer.stop()
        }
        errorMessage = nil

        if let syncCoordinator {
            do {
                try await syncCoordinator.deleteNote(noteID: note.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            if let path = note.localAudioPath, !path.isEmpty {
                try? FileManager.default.removeItem(atPath: path)
            }
            note.deletedAt = Date()
            try? modelContext.save()
        }
    }
}
