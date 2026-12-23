import SwiftUI

struct ReflectWithMeSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.openURL) private var openURL
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    @Bindable var session: ReflectWithMeSession
    let hasAIConsent: Bool

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        VStack(alignment: .leading, spacing: 16) {
            BookDetailSheetHeaderView(
                title: "Reflect with me",
                systemImage: "sparkles",
                bookTitle: session.bookTitle,
                isCloseDisabled: session.isSaving,
                onClose: handleClose
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch session.loadState {
                    case .loading:
                        HStack(spacing: 12) {
                            ProgressView()
                                .tint(palette.accentText)
                            Text("Preparing a question from your notes...")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .padding(.top, 12)

                    case .insufficientNotes:
                        VStack(spacing: 16) {
                            ContentUnavailableView(
                                "Need a bit more material",
                                systemImage: "note.text",
                                description: Text("Add another note to this book and come back for a new question.")
                            )
                            Button("Close", action: handleClose)
                                .buttonStyle(SecondaryButtonStyle())
                        }

                    case let .failed(message):
                        InlineErrorBannerView(
                            message: message,
                            style: .error,
                            retryTitle: isReadOnly ? nil : "Try again",
                            onRetry: isReadOnly ? nil : { handleRetry() }
                        )

                    case .ready:
                        if let question = session.currentQuestion {
                            ReflectWithMeReadyContentView(
                                session: session,
                                question: question,
                                isReadOnly: isReadOnly,
                                onOpenSettings: handleOpenSettings,
                                onFollowUp: handleFollowUp,
                                onCancelDictation: handleCancelDictation,
                                onStartDictation: handleStartDictation,
                                onStartTyping: handleStartTyping,
                                onSave: handleSave,
                                onAnotherQuestion: handleAnotherQuestion,
                                onSkip: handleSkip
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(session.hasUnsavedWork || session.isSaving)
        .task(id: session.loadTrigger) {
            await session.loadQuestionIfNeeded(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
        }
        .onChange(of: hasAIConsent, initial: true) {
            session.updateAccessState(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
        }
        .onChange(of: isReadOnly, initial: true) {
            session.updateAccessState(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
        }
        .onDisappear {
            session.handleDisappear()
        }
        .confirmationDialog(
            session.pendingDiscardAction == .cancelDictation
                ? "Cancel recording?"
                : "Discard your answer?",
            item: $session.pendingDiscardAction,
            titleVisibility: .visible
        ) { action in
            Button(
                action == .cancelDictation ? "Delete recording" : "Discard",
                role: .destructive
            ) {
                if session.confirmPendingDiscard(action, hasAIConsent: hasAIConsent, isReadOnly: isReadOnly) {
                    dismiss()
                }
            }
            Button(action == .cancelDictation ? "Keep recording" : "Keep editing", role: .cancel) {}
        } message: { action in
            Text(
                action == .cancelDictation
                    ? "Your active voice recording will be deleted. Typed text stays in the editor."
                    : "Your draft answer or active recording will be deleted."
            )
        }
    }

    private func handleClose() {
        if session.requestAction(.close, hasAIConsent: hasAIConsent, isReadOnly: isReadOnly) {
            dismiss()
        }
    }

    private func handleSkip() {
        if session.requestAction(.skip, hasAIConsent: hasAIConsent, isReadOnly: isReadOnly) {
            dismiss()
        }
    }

    private func handleAnotherQuestion() {
        session.requestAction(.anotherQuestion, hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
    }

    private func handleCancelDictation() {
        session.requestAction(.cancelDictation, hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
    }

    private func handleFollowUp(_ action: ReflectWithMeSession.FollowUpAction) {
        session.requestAction(.followUp(action), hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
    }

    private func handleRetry() {
        session.retryLoad(hasAIConsent: hasAIConsent, isReadOnly: isReadOnly)
    }

    private func handleStartTyping() {
        guard !isReadOnly else { return }
        session.isEditing = true
    }

    private func handleStartDictation() {
        let preferOnDevice = preferOnDeviceSpeech
        let consent = hasAIConsent
        let readOnly = isReadOnly
        Task {
            await session.startVoiceDictation(
                preferOnDevice: preferOnDevice,
                hasAIConsent: consent,
                isReadOnly: readOnly
            )
        }
    }

    private func handleSave() {
        let readOnly = isReadOnly
        Task {
            if await session.saveAnswer(isReadOnly: readOnly) {
                dismiss()
            }
        }
    }

    private func handleOpenSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}
