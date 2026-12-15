import ReflectionReadCore
import SwiftUI

struct BookNoteCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.libraryIsReadOnly) private var isReadOnly
    @Environment(\.libraryTransfersEnabled) private var transfersEnabled

    let note: LocalNote
    let audioPlayer: VoiceAudioPlayerController
    let hasAIConsent: Bool
    let isSummarizing: Bool
    let canRefreshSummary: Bool
    var isHighlighted: Bool = false
    let onTogglePlayback: () -> Void
    let onSeek: (Double) -> Void
    let onEdit: () -> Void
    let onRetryTranscription: () -> Void
    let onRequestConsent: () -> Void
    let onUpgradeToPro: (String?) -> Void
    let onRefreshSummary: () -> Void
    let onDelete: () -> Void

    @State private var isOriginalExpanded = false

    private var trimmedSummary: String? {
        note.trimmedSummary
    }

    private var hasNoteContent: Bool {
        note.hasContent
    }

    private var hasSummary: Bool {
        trimmedSummary != nil && hasNoteContent
    }

    private var hasBadge: Bool {
        isSummarizing || hasSummary
    }

    private var originalSectionTitle: String {
        note.kind == .voice ? "Original transcript" : "Original note"
    }

    private var originalToggleTitle: String {
        switch (note.kind, isOriginalExpanded) {
        case (.voice, false): "View original transcript"
        case (.voice, true): "Hide original transcript"
        case (_, false): "View original note"
        case (_, true): "Hide original note"
        }
    }

    private var formattedTimestamp: String {
        note.createdAt.readerTimestamp
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: note.kind == .voice ? "waveform.badge.mic" : "doc.text")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityHidden(true)

                    if dynamicTypeSize.isAccessibilitySize {
                        Text(formattedTimestamp)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                    } else if hasBadge {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text(formattedTimestamp)
                                    .font(AppTypography.footnote)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                    .fixedSize()
                                Spacer(minLength: 4)
                                NoteSummaryStatusBadge(
                                    isSummarizing: isSummarizing,
                                    hasSummary: hasSummary,
                                    palette: palette
                                )
                                .fixedSize()
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(formattedTimestamp)
                                    .font(AppTypography.footnote)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                NoteSummaryStatusBadge(
                                    isSummarizing: isSummarizing,
                                    hasSummary: hasSummary,
                                    palette: palette
                                )
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        Text(formattedTimestamp)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        Spacer()
                    }

                    Menu {
                        if note.kind == .text || hasNoteContent {
                            Button("Edit note", systemImage: "pencil", action: onEdit)
                        }
                        if canRefreshSummary && !isSummarizing {
                            Button(
                                hasSummary ? "Refresh AI summary" : "Generate AI summary",
                                systemImage: "sparkles",
                                action: onRefreshSummary
                            )
                        }
                        if note.kind == .voice && note.transcriptionStatus == .failed {
                            Button("Retry transcription", systemImage: "arrow.clockwise", action: onRetryTranscription)
                        }
                        Divider()
                        Button("Delete note", systemImage: "trash", role: .destructive, action: onDelete)
                    } label: {
                        Label("Note options", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .disabled(isReadOnly)
                    .opacity(isReadOnly ? 0.4 : 1)
                }

                if dynamicTypeSize.isAccessibilitySize && hasBadge {
                    NoteSummaryStatusBadge(
                        isSummarizing: isSummarizing,
                        hasSummary: hasSummary,
                        palette: palette
                    )
                }
            }

            if note.kind == .voice {
                let rawPeaks = note.waveformPeaks
                let displayedPeaks =
                    rawPeaks.count > 24
                    ? WaveformPeakSampler.resample(rawPeaks, to: 24)
                    : rawPeaks
                VoiceNotePlaybackRow(
                    noteID: note.id,
                    displayedPeaks: displayedPeaks,
                    audioDurationSec: note.audioDurationSec,
                    transcriptionStatus: note.transcriptionStatus,
                    audioPlayer: audioPlayer,
                    palette: palette,
                    onTogglePlayback: onTogglePlayback,
                    onSeek: onSeek,
                    onRetryTranscription: onRetryTranscription
                )
                .disabled(!transfersEnabled && (note.localAudioPath?.isEmpty ?? true))

                if !isReadOnly && !hasAIConsent && note.transcriptionStatus != .ready {
                    Button("Enable AI transcription", systemImage: "sparkles", action: onRequestConsent)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.accent)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                        .buttonStyle(.plain)
                }
            }

            if let summary = trimmedSummary, hasNoteContent {
                NoteSummaryBodyView(
                    summary: summary,
                    originalSectionTitle: originalSectionTitle,
                    originalToggleTitle: originalToggleTitle,
                    originalContent: note.content,
                    palette: palette,
                    isOriginalExpanded: $isOriginalExpanded
                )
            } else if hasNoteContent {
                Text(note.content)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else if note.kind == .voice && !isReadOnly {
                voicePlaceholderCaption(palette: palette)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .editorialCard(cornerRadius: 16)
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.accent.opacity(isHighlighted ? 1 : 0), lineWidth: 2)
        }
        .onChange(of: hasSummary) { _, newValue in
            if !newValue {
                isOriginalExpanded = false
            }
        }
    }

    @ViewBuilder
    private func voicePlaceholderCaption(palette: AppPalette) -> some View {
        switch note.transcriptionStatus {
        case .failed:
            let rawErrorText =
                note.transcriptionError ?? "Transcription failed. Tap Retry to transcribe this recording again."
            let errorText = AppErrorMapper.fromMessage(rawErrorText, context: .transcribeVoice).message
            let isQuotaError =
                rawErrorText.localizedCaseInsensitiveContains("quota")
                || rawErrorText.localizedCaseInsensitiveContains("limit reached")
                || errorText.localizedCaseInsensitiveContains("monthly voice transcription limit")

            VStack(alignment: .leading, spacing: 6) {
                InlineErrorBannerView(message: errorText, style: .error)

                if isQuotaError {
                    Button("Upgrade to Pro") {
                        onUpgradeToPro(errorText)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                }
            }

        case .pendingUpload, .processing, .unspecified:
            Text(
                hasAIConsent
                    ? "Audio saved on device. Your transcript will appear here once transcription completes."
                    : "Audio saved on this iPhone. Turn on Cloud AI or on-device transcription in Me to transcribe voice notes."
            )
            .font(AppTypography.footnote)
            .foregroundStyle(palette.textSecondary)
            .italic()
            .fixedSize(horizontal: false, vertical: true)

        case .ready:
            EmptyView()
        }
    }
}

private struct VoiceNotePlaybackRow: View {
    @Environment(\.libraryIsReadOnly) private var isReadOnly

    let noteID: String
    let displayedPeaks: [Float]
    let audioDurationSec: Int?
    let transcriptionStatus: TranscriptionStatusValue
    let audioPlayer: VoiceAudioPlayerController
    let palette: AppPalette
    let onTogglePlayback: () -> Void
    let onSeek: (Double) -> Void
    let onRetryTranscription: () -> Void

    var body: some View {
        let isThisNoteActive = audioPlayer.playingNoteID == noteID
        let isLoadingAudio = audioPlayer.loadingNoteID == noteID
        let isPlaying = isThisNoteActive && audioPlayer.isPlaying
        let playbackProgress = isThisNoteActive ? audioPlayer.progress : 0
        let currentPlaybackTime = isThisNoteActive ? audioPlayer.currentTime : 0
        let durationLabel =
            if isThisNoteActive, currentPlaybackTime > 0 {
                WaveformPeakSampler.formatDuration(Int(currentPlaybackTime.rounded(.down)))
            } else {
                WaveformPeakSampler.formatDuration(audioDurationSec ?? 0)
            }

        let playbackControls = HStack(spacing: 10) {
            Button(action: onTogglePlayback) {
                Group {
                    if isLoadingAudio {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.onAccent)
                            .frame(width: 30, height: 30)
                            .background(palette.accent, in: Circle())
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Pause voice note" : "Play voice note")

            WaveformBarsView(
                peaks: displayedPeaks,
                progress: playbackProgress,
                activeColor: palette.accent,
                inactiveColor: palette.textSecondary.opacity(0.68),
                barWidth: 2.2,
                barSpacing: 2.0,
                height: 22,
                onSeek: isThisNoteActive ? onSeek : nil
            )
        }
        .padding(.leading, -6)

        let duration = Text(durationLabel)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.textSecondary)

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                playbackControls
                if !isReadOnly { statusBadge }
                Spacer(minLength: 0)
                duration
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    playbackControls
                    Spacer(minLength: 0)
                    duration
                }
                if !isReadOnly { statusBadge }
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch transcriptionStatus {
        case .ready:
            Text("Voice → transcript")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background {
                    Capsule()
                        .fill(palette.surfaceSecondary)
                        .stroke(palette.border.opacity(0.75), lineWidth: 1)
                }

        case .pendingUpload, .unspecified:
            Text("Saved offline")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.surfaceSecondary, in: Capsule())

        case .processing:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(palette.accent)
                Text("Transcribing")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(palette.surfaceSecondary, in: Capsule())

        case .failed:
            Button(action: onRetryTranscription) {
                Label("Retry", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.destructive)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background {
                        Capsule()
                            .fill(palette.surfaceSecondary)
                            .stroke(palette.destructive.opacity(0.5), lineWidth: 1)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

private struct NoteSummaryStatusBadge: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let isSummarizing: Bool
    let hasSummary: Bool
    let palette: AppPalette

    var body: some View {
        let lineLimit: Int? = dynamicTypeSize.isAccessibilitySize ? nil : 1
        if isSummarizing {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(palette.accent)
                Text("Summarizing")
                    .font(AppTypography.chip)
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(palette.surfaceSecondary, in: Capsule())
            .lineLimit(lineLimit)
            .accessibilityElement(children: .combine)
        } else if hasSummary {
            Text("AI summary")
                .font(AppTypography.chip)
                .foregroundStyle(palette.chipForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background {
                    Capsule()
                        .fill(palette.reflectionStay)
                        .stroke(palette.border.opacity(0.6), lineWidth: 1)
                }
                .lineLimit(lineLimit)
        }
    }
}

private struct NoteSummaryBodyView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let summary: String
    let originalSectionTitle: String
    let originalToggleTitle: String
    let originalContent: String
    let palette: AppPalette
    @Binding var isOriginalExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(summary)
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if isOriginalExpanded {
                Divider()
                    .overlay(palette.border)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityHidden(true)

                        Text(originalSectionTitle)
                            .font(AppTypography.subheadline.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                    }

                    Text(originalContent)
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            Divider()
                .overlay(palette.border)

            Button(action: toggleOriginalExpansion) {
                HStack(spacing: 8) {
                    Image(systemName: isOriginalExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)

                    Text(originalToggleTitle)
                        .font(AppTypography.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)

                    Spacer()
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func toggleOriginalExpansion() {
        if reduceMotion {
            isOriginalExpanded.toggle()
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                isOriginalExpanded.toggle()
            }
        }
    }
}
