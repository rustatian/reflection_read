import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class VoiceDictationController {
    enum State: Equatable, Sendable {
        case idle
        case recording
        case transcribing
    }

    enum Failure: Error, Equatable, Sendable {
        case api(APIError)
        case emptyTranscript
        case unavailable
        case localOnlyNoCloud
    }

    typealias TranscribeHandler = @MainActor (URL, Int) async -> VoiceTranscriptionOutcome
    typealias ResultHandler = @MainActor (Result<String, Failure>) -> Void

    static let temporaryDirectoryURL: URL = FileManager.default.temporaryDirectory
        .appending(path: "ReflectionReadDictation", directoryHint: .isDirectory)

    private(set) var state: State = .idle
    private(set) var errorMessage: String?
    let recorder: any VoiceDictationRecording

    private var transcriptionTask: Task<Void, Never>?
    private var activeTranscriptionFileURL: URL?
    private var transcriptionGeneration: UInt64 = 0
    private var pendingTranscribe: TranscribeHandler?
    private var pendingOnResult: ResultHandler?
    private var isStarting = false
    private var startGeneration: UInt64 = 0

    init(recorder: any VoiceDictationRecording) {
        self.recorder = recorder
        self.recorder.onAutoFinalize = { [weak self] completed in
            self?.handleAutoFinalize(completed)
        }
    }

    convenience init(audioDirectory: URL = VoiceDictationController.temporaryDirectoryURL) {
        let store = VoiceAudioFileStore(audioDirectory: audioDirectory)
        self.init(recorder: VoiceRecorderController(audioFileStore: store))
    }

    isolated deinit {
        transcriptionTask?.cancel()
        recorder.cancelRecording()
        if let activeTranscriptionFileURL {
            try? FileManager.default.removeItem(at: activeTranscriptionFileURL)
        }
    }

    static func wipeAllTemporaryDictationFiles(in directory: URL = temporaryDirectoryURL) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    func startRecording(
        transcribe: @escaping TranscribeHandler,
        onResult: @escaping ResultHandler
    ) async -> Bool {
        guard state == .idle, !isStarting else { return false }
        isStarting = true
        startGeneration &+= 1
        let generation = startGeneration
        // Keep isStarting true until recorder.startRecording() finishes so cancel() plus restart stays serialized.
        defer {
            isStarting = false
        }
        errorMessage = nil
        pendingTranscribe = transcribe
        pendingOnResult = onResult

        let started = await recorder.startRecording()
        guard !Task.isCancelled, startGeneration == generation else {
            if started {
                recorder.cancelRecording()
            }
            if startGeneration == generation {
                clearPending()
            }
            return false
        }
        guard started else {
            errorMessage = recorder.errorMessage
            clearPending()
            return false
        }
        state = .recording
        return true
    }

    func stopAndTranscribe() {
        guard state == .recording else { return }
        let transcribe = pendingTranscribe
        let onResult = pendingOnResult
        guard let completed = recorder.stopAndFinalize() else {
            state = .idle
            errorMessage = recorder.errorMessage
            clearPending()
            return
        }
        guard let transcribe, let onResult else {
            try? FileManager.default.removeItem(at: completed.fileURL)
            state = .idle
            clearPending()
            return
        }
        _ = processCompletedRecording(completed, transcribe: transcribe, onResult: onResult)
    }

    @discardableResult
    func processCompletedRecording(
        _ completed: CompletedVoiceRecording,
        transcribe: @escaping TranscribeHandler,
        onResult: @escaping ResultHandler
    ) -> Task<Void, Never> {
        transcriptionTask?.cancel()
        if let previousFile = activeTranscriptionFileURL, previousFile != completed.fileURL {
            try? FileManager.default.removeItem(at: previousFile)
        }

        transcriptionGeneration &+= 1
        let generation = transcriptionGeneration
        activeTranscriptionFileURL = completed.fileURL
        errorMessage = nil
        state = .transcribing

        let task = Task { @MainActor [weak self] in
            var didFinish = false
            defer {
                if !didFinish {
                    if let self {
                        if self.transcriptionGeneration == generation {
                            self.finishTranscription(fileURL: completed.fileURL)
                        } else if self.activeTranscriptionFileURL != completed.fileURL {
                            try? FileManager.default.removeItem(at: completed.fileURL)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: completed.fileURL)
                    }
                }
            }

            let outcome = await transcribe(completed.fileURL, completed.durationSec)
            guard !Task.isCancelled, let self, self.transcriptionGeneration == generation else {
                return
            }

            didFinish = true
            self.finishTranscription(fileURL: completed.fileURL)

            switch outcome {
            case let .transcribed(rawTranscript, _):
                let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.errorMessage = "Could not detect speech. Try again or type your answer."
                    onResult(.failure(.emptyTranscript))
                } else {
                    onResult(.success(trimmed))
                }

            case let .failed(apiError):
                self.errorMessage = AppErrorMapper.message(for: apiError, context: .transcribeVoice)
                onResult(.failure(.api(apiError)))

            case .deferredToOutbox:
                self.errorMessage = "Transcription is unavailable right now. Try again or type your answer."
                onResult(.failure(.unavailable))

            case .localOnlyNoCloud:
                self.errorMessage =
                    "On-device speech recognition is unavailable. Turn on Cloud AI in Settings or type your answer."
                onResult(.failure(.localOnlyNoCloud))
            }
        }
        transcriptionTask = task
        return task
    }

    func cancel() {
        startGeneration &+= 1
        transcriptionGeneration &+= 1
        transcriptionTask?.cancel()
        transcriptionTask = nil
        recorder.cancelRecording()
        if let activeTranscriptionFileURL {
            try? FileManager.default.removeItem(at: activeTranscriptionFileURL)
            self.activeTranscriptionFileURL = nil
        }
        clearPending()
        errorMessage = nil
        state = .idle
    }

    func clearError() {
        errorMessage = nil
    }

    private func handleAutoFinalize(_ completed: CompletedVoiceRecording) {
        guard state == .recording, let transcribe = pendingTranscribe, let onResult = pendingOnResult else {
            try? FileManager.default.removeItem(at: completed.fileURL)
            return
        }
        _ = processCompletedRecording(completed, transcribe: transcribe, onResult: onResult)
    }

    private func finishTranscription(fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL)
        activeTranscriptionFileURL = nil
        transcriptionTask = nil
        clearPending()
        if state == .transcribing {
            state = .idle
        }
    }

    private func clearPending() {
        pendingTranscribe = nil
        pendingOnResult = nil
    }
}
