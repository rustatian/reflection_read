import SwiftUI

struct ReflectWithMeRecordingCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let recorder: any VoiceDictationRecording
    let isReadOnly: Bool
    let onStopAndTranscribe: () -> Void
    let onCancelRecording: () -> Void

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)
        let elapsedSeconds = recorder.elapsedSeconds
        let remaining = max(0, WaveformPeakSampler.maxRecordingDurationSec - elapsedSeconds)
        let isNearLimit = remaining <= 30

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(palette.destructive)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(
                    "\(WaveformPeakSampler.formatDuration(elapsedSeconds)) / \(WaveformPeakSampler.formatDuration(WaveformPeakSampler.maxRecordingDurationSec))"
                )
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(isNearLimit ? palette.destructive : palette.textPrimary)
                .accessibilityLabel(
                    "Recording time \(elapsedSeconds) seconds of \(WaveformPeakSampler.maxRecordingDurationSec) seconds"
                )

                Spacer()

                Text("Listening")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
            }

            WaveformBarsView(
                peaks: Array(recorder.liveWaveform.suffix(22)),
                progress: 1.0,
                activeColor: palette.voiceWaveform,
                inactiveColor: palette.voiceWaveform.opacity(0.45),
                barWidth: 2.5,
                barSpacing: 2.5,
                height: 28
            )
            .frame(maxWidth: .infinity)

            Button(action: onStopAndTranscribe) {
                Label("Stop and transcribe", systemImage: "stop.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isReadOnly)

            Button("Cancel recording", action: onCancelRecording)
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 18, background: palette.surfaceSecondary)
    }
}
