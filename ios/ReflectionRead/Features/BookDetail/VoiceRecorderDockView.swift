import SwiftUI

struct VoiceRecorderDockView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookPaletteOverride) private var bookPaletteOverride

    let recorder: VoiceRecorderController
    let onStartRecording: () -> Void
    let onStopAndSave: () -> Void
    let onCancelRecording: () -> Void
    let onWriteTextNote: () -> Void

    private static let idleSidePeaks: [Float] = [0.22, 0.42, 0.78, 0.48, 0.92, 0.56, 0.32]

    var body: some View {
        let palette = AppPalette.resolved(for: colorScheme, override: bookPaletteOverride)

        Group {
            if recorder.isRecording {
                VoiceRecorderActiveControlsView(
                    recorder: recorder,
                    palette: palette,
                    onStopAndSave: onStopAndSave,
                    onCancelRecording: onCancelRecording
                )
            } else {
                idleControls(palette: palette)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            shape
                .fill(palette.reflectionStay)
                .stroke(palette.border.opacity(0.85), lineWidth: 1)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func idleControls(palette: AppPalette) -> some View {
        HStack(spacing: 12) {
            WaveformBarsView(
                peaks: Self.idleSidePeaks,
                inactiveColor: palette.voiceWaveform.opacity(0.65),
                barWidth: 2.5,
                barSpacing: 2.5,
                height: 24
            )
            .accessibilityHidden(true)

            Button(action: onStartRecording) {
                HStack(spacing: 8) {
                    Image(systemName: "mic")
                        .font(.system(size: 16, weight: .semibold))
                        .accessibilityHidden(true)

                    ViewThatFits(in: .horizontal) {
                        Text("Record a thought")
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .lineLimit(1)
                        Text("Record")
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(
                DockAccentCapsuleButtonStyle(
                    palette: palette,
                    horizontalPadding: 20,
                    minHeight: 46,
                    fillsWidth: true
                )
            )
            .accessibilityLabel("Record a thought")

            Button("Write text note", systemImage: "square.and.pencil", action: onWriteTextNote)
                .labelStyle(.iconOnly)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .frame(width: 44, height: 44)
                .background(palette.surface, in: Circle())
                .overlay {
                    Circle().stroke(palette.border, lineWidth: 1)
                }
                .buttonStyle(.plain)
        }
    }
}

private struct VoiceRecorderActiveControlsView: View {
    let recorder: VoiceRecorderController
    let palette: AppPalette
    let onStopAndSave: () -> Void
    let onCancelRecording: () -> Void

    var body: some View {
        let elapsedSeconds = recorder.elapsedSeconds
        let remaining = max(0, WaveformPeakSampler.maxRecordingDurationSec - elapsedSeconds)
        let isNearLimit = remaining <= 30

        HStack(spacing: 10) {
            Button("Cancel recording", systemImage: "xmark", action: onCancelRecording)
                .labelStyle(.iconOnly)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 44, height: 44)
                .background(palette.surface, in: Circle())
                .overlay {
                    Circle().stroke(palette.border, lineWidth: 1)
                }
                .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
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
                }

                WaveformBarsView(
                    peaks: Array(recorder.liveWaveform.suffix(22)),
                    progress: 1.0,
                    activeColor: palette.voiceWaveform,
                    inactiveColor: palette.voiceWaveform.opacity(0.55),
                    barWidth: 2.5,
                    barSpacing: 2.0,
                    height: 20
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onStopAndSave) {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .accessibilityHidden(true)
                    Text("Save")
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                }
            }
            .buttonStyle(
                DockAccentCapsuleButtonStyle(
                    palette: palette,
                    horizontalPadding: 16,
                    minHeight: 44
                )
            )
        }
    }
}

private struct DockAccentCapsuleButtonStyle: ButtonStyle {
    let palette: AppPalette
    let horizontalPadding: CGFloat
    let minHeight: CGFloat
    var fillsWidth = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(palette.onAccent)
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: minHeight)
            .background {
                Capsule()
                    .fill(configuration.isPressed ? palette.buttonPressed : palette.buttonBackground)
            }
    }
}
