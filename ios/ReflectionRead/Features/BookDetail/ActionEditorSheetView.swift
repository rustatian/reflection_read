import ReflectionReadCore
import SwiftUI

struct ActionEditorSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.openURL) private var openURL
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    @Bindable var session: ActionEditorSession
    let hasAIConsent: Bool

    @FocusState private var isTextFocused: Bool

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let trimmedScalarCount = ActionOptionValidator.trimmedScalarCount(session.text)
        let controlsDisabled = session.isSaving || isReadOnly

        VStack(alignment: .leading, spacing: 16) {
            BookDetailSheetHeaderView(
                title: session.title,
                systemImage: "target",
                bookTitle: session.bookTitle,
                isCloseDisabled: session.isSaving,
                onClose: handleClose
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = session.inlineError {
                        BookDetailErrorBannerView(
                            message: error.message,
                            opensSettings: error.opensSettings,
                            followUpTitle: error.followUp.map {
                                $0 == .requestAIConsent ? "Enable Cloud AI" : "Upgrade to Pro"
                            },
                            onDismiss: { session.clearError() },
                            onOpenSettings: handleOpenSettings,
                            onFollowUp: error.followUp.map { followUp in
                                { session.requestAction(.followUp(followUp)) }
                            }
                        )
                    }

                    HStack {
                        Text("My action")
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)

                        Spacer()

                        if isTextFocused {
                            Button("Done") {
                                isTextFocused = false
                            }
                            .font(.system(.footnote, design: .default, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                            .buttonStyle(.plain)
                        }
                    }

                    switch session.dictation.state {
                    case .recording:
                        ReflectWithMeRecordingCardView(
                            recorder: session.dictation.recorder,
                            isReadOnly: isReadOnly,
                            onStopAndTranscribe: { session.stopVoiceDictation(isReadOnly: isReadOnly) },
                            onCancelRecording: handleCancelDictation
                        )

                    case .transcribing:
                        ReflectWithMeTranscribingCardView(onCancel: handleCancelDictation)

                    case .idle:
                        VStack(alignment: .leading, spacing: 8) {
                            TextField(
                                "Write one concrete step you want to try...",
                                text: $session.text,
                                axis: .vertical
                            )
                            .font(AppTypography.body)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(4...8)
                            .focused($isTextFocused)
                            .accessibilityLabel("My action")
                            .disabled(controlsDisabled)

                            Button {
                                isTextFocused = false
                                handleStartDictation()
                            } label: {
                                Label("Dictate", systemImage: "mic")
                                    .font(.system(.footnote, design: .default, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(minHeight: 44, alignment: .leading)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .disabled(controlsDisabled)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .editorialCard(cornerRadius: 16, background: palette.surfaceSecondary)

                        if trimmedScalarCount >= ActionOptionValidator.actionWarningThreshold {
                            Text("\(trimmedScalarCount) / \(ActionOptionValidator.maxActionScalars) characters")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(
                                    trimmedScalarCount > ActionOptionValidator.maxActionScalars
                                        ? palette.destructive
                                        : palette.textSecondary
                                )
                        }

                        Button {
                            isTextFocused = false
                            handleSave()
                        } label: {
                            if session.isSaving {
                                ProgressView()
                                    .accessibilityLabel("Saving action")
                            } else {
                                Label("Save", systemImage: "checkmark")
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(!session.canSave(isReadOnly: isReadOnly))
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
                : "Discard your action?",
            item: $session.pendingDiscardAction,
            titleVisibility: .visible
        ) { action in
            Button(
                action == .cancelDictation ? "Delete recording" : "Discard",
                role: .destructive
            ) {
                if session.confirmPendingDiscard(action) {
                    dismiss()
                }
            }
            Button(action == .cancelDictation ? "Keep recording" : "Keep editing", role: .cancel) {}
        } message: { action in
            Text(
                action == .cancelDictation
                    ? "Your active voice recording will be deleted. Typed text stays in the editor."
                    : "Your unsaved action text or active recording will be deleted."
            )
        }
    }

    private func handleClose() {
        if session.requestAction(.close) {
            dismiss()
        }
    }

    private func handleCancelDictation() {
        session.requestAction(.cancelDictation)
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
            if await session.save(isReadOnly: readOnly) {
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
