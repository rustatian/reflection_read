import AVFoundation
import Foundation
import Observation
import OSLog
import ReflectionReadCore

struct CompletedVoiceRecording: Sendable, Equatable {
    let noteID: String
    let fileURL: URL
    let durationSec: Int
    let sizeBytes: Int
    let waveformPeaks: [Float]
    let createdAt: Date
}

@MainActor
@Observable
final class VoiceRecorderController {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "VoiceRecorderController"
    )

    static let aacRecordingSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 24_000.0,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 32_000,
        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
    ]

    private(set) var isRecording = false
    private(set) var elapsedSeconds = 0
    private(set) var liveWaveform: [Float] = Array(repeating: 0.08, count: WaveformPeakSampler.targetBarCount)
    var errorMessage: String?

    var onAutoFinalize: (@MainActor (CompletedVoiceRecording) -> Void)?

    private let audioFileStore: VoiceAudioFileStore
    private var recorder: AVAudioRecorder?
    private var recorderDelegate: RecorderDelegate?
    private var activeNoteID: String?
    private var activeFileURL: URL?
    private var startedAt: Date?
    private var rawSamples: [Float] = []
    private var meterTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var activeSessionGeneration: UInt64?
    private var isStarting = false
    private var startGeneration: UInt64 = 0

    init(audioFileStore: VoiceAudioFileStore = .shared) {
        self.audioFileStore = audioFileStore
    }

    isolated deinit {
        meterTask?.cancel()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        recorder?.stop()
    }

    func startRecording() async -> Bool {
        guard !isRecording, !isStarting else { return false }
        isStarting = true
        startGeneration &+= 1
        let generation = startGeneration
        defer {
            if startGeneration == generation {
                isStarting = false
            }
        }
        errorMessage = nil

        let hasPermission = await requestMicrophonePermission()
        guard !Task.isCancelled, startGeneration == generation else { return false }
        guard hasPermission else {
            errorMessage = "Allow microphone access in Settings to record voice thoughts."
            return false
        }

        let noteID = UUIDv7.generate()
        let fileURL: URL
        do {
            fileURL = try audioFileStore.audioFileURL(noteID: noteID)
        } catch {
            errorMessage = "Could not prepare local storage for voice recording."
            return false
        }

        var activatedSessionGeneration: UInt64?
        do {
            let sessionGeneration = try await AudioSessionManager.shared.activateForRecording()
            activatedSessionGeneration = sessionGeneration
            guard !Task.isCancelled, startGeneration == generation else {
                await AudioSessionManager.shared.deactivate(generation: sessionGeneration)
                return false
            }

            let audioRecorder = try AVAudioRecorder(url: fileURL, settings: Self.aacRecordingSettings)
            let delegate = RecorderDelegate { [weak self] in
                self?.handleEncodeFailure()
            }
            audioRecorder.delegate = delegate
            audioRecorder.isMeteringEnabled = true

            guard audioRecorder.prepareToRecord(), audioRecorder.record() else {
                try? FileManager.default.removeItem(at: fileURL)
                await AudioSessionManager.shared.deactivate(generation: sessionGeneration)
                errorMessage = "Could not start the microphone recorder."
                return false
            }

            self.activeSessionGeneration = sessionGeneration
            self.recorder = audioRecorder
            self.recorderDelegate = delegate
            self.activeNoteID = noteID
            self.activeFileURL = fileURL
            self.startedAt = Date()
            self.rawSamples = []
            self.elapsedSeconds = 0
            self.liveWaveform = Array(repeating: 0.08, count: WaveformPeakSampler.targetBarCount)
            self.isRecording = true

            installInterruptionObserver()
            startMeteringLoop()
            return true
        } catch {
            Self.logger.error("Voice recorder start failed: \(error.localizedDescription, privacy: .private)")
            try? FileManager.default.removeItem(at: fileURL)
            if let activatedSessionGeneration {
                await AudioSessionManager.shared.deactivate(generation: activatedSessionGeneration)
            }
            errorMessage = "Could not access the microphone right now."
            return false
        }
    }

    func stopAndFinalize() -> CompletedVoiceRecording? {
        guard isRecording, let recorder, let noteID = activeNoteID, let fileURL = activeFileURL else {
            return nil
        }

        // Capture duration before AVAudioRecorder.stop() resets currentTime to zero.
        let measuredTime = max(recorder.currentTime, Double(elapsedSeconds))
        let recordedAt = startedAt ?? Date()
        let collectedSamples = rawSamples

        teardownRecorderSession()

        let durationSec = max(1, min(WaveformPeakSampler.maxRecordingDurationSec, Int(measuredTime.rounded())))
        let fileSize: Int
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            errorMessage = "Could not read recorded voice file."
            return nil
        }

        guard fileSize >= 1 else {
            try? FileManager.default.removeItem(at: fileURL)
            errorMessage = "Recording was empty. Try recording again."
            return nil
        }
        guard fileSize <= WaveformPeakSampler.maxVoiceBytes else {
            try? FileManager.default.removeItem(at: fileURL)
            errorMessage = "Voice recording exceeded the 2 MB upload limit."
            return nil
        }

        do {
            try audioFileStore.applyProtection(to: fileURL)
        } catch {
            Self.logger.error(
                "Failed to protect voice recording file: \(error.localizedDescription, privacy: .private)")
        }

        let peaks = WaveformPeakSampler.resample(collectedSamples, to: WaveformPeakSampler.targetBarCount)
        return CompletedVoiceRecording(
            noteID: noteID,
            fileURL: fileURL,
            durationSec: durationSec,
            sizeBytes: fileSize,
            waveformPeaks: peaks,
            createdAt: recordedAt
        )
    }

    func cancelRecording() {
        startGeneration &+= 1
        isStarting = false
        let fileToRemove = activeFileURL
        teardownRecorderSession()
        if let fileToRemove {
            try? FileManager.default.removeItem(at: fileToRemove)
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    private func startMeteringLoop() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.isRecording, let recorder = self.recorder else {
                    break
                }

                recorder.updateMeters()
                let normalized = WaveformPeakSampler.normalizedPower(decibels: recorder.averagePower(forChannel: 0))
                self.rawSamples.append(normalized)
                if !self.liveWaveform.isEmpty {
                    self.liveWaveform.removeFirst()
                }
                self.liveWaveform.append(normalized)

                let currentSec = Int(recorder.currentTime.rounded(.down))
                if currentSec != self.elapsedSeconds {
                    self.elapsedSeconds = min(WaveformPeakSampler.maxRecordingDurationSec, max(0, currentSec))
                }

                if recorder.currentTime >= Double(WaveformPeakSampler.maxRecordingDurationSec) {
                    if let completed = self.stopAndFinalize() {
                        self.onAutoFinalize?(completed)
                    }
                    break
                }
            }
        }
    }

    private func installInterruptionObserver() {
        removeInterruptionObserver()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                if let completed = self.stopAndFinalize() {
                    self.onAutoFinalize?(completed)
                }
            }
        }
    }

    private func removeInterruptionObserver() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
    }

    private func handleEncodeFailure() {
        cancelRecording()
        errorMessage = "Voice recording stopped due to an audio encoding error."
    }

    private func teardownRecorderSession() {
        meterTask?.cancel()
        meterTask = nil
        removeInterruptionObserver()

        recorder?.stop()
        recorder = nil
        recorderDelegate = nil
        activeNoteID = nil
        activeFileURL = nil
        startedAt = nil
        rawSamples = []
        isRecording = false
        elapsedSeconds = 0

        if let generation = activeSessionGeneration {
            activeSessionGeneration = nil
            Task {
                await AudioSessionManager.shared.deactivate(generation: generation)
            }
        }
    }
}

private final class RecorderDelegate: NSObject, AVAudioRecorderDelegate, Sendable {
    private let onError: @MainActor @Sendable () -> Void

    init(onError: @escaping @MainActor @Sendable () -> Void) {
        self.onError = onError
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        Task { @MainActor [onError] in
            onError()
        }
    }
}

extension VoiceRecorderController: VoiceDictationRecording {}
