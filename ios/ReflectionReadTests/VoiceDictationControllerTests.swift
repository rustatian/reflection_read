import Foundation
import Observation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

@MainActor
@Observable
private final class StubVoiceDictationRecorder: VoiceDictationRecording {
    var elapsedSeconds = 0
    var liveWaveform: [Float] = []
    var errorMessage: String?
    var onAutoFinalize: (@MainActor (CompletedVoiceRecording) -> Void)?

    var startResult = true
    var stopResult: CompletedVoiceRecording?
    var startHook: (@MainActor () async -> Void)?
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var cancelCalls = 0

    func startRecording() async -> Bool {
        startCalls += 1
        if let startHook {
            await startHook()
        }
        guard startResult else { return false }
        return true
    }

    func stopAndFinalize() -> CompletedVoiceRecording? {
        stopCalls += 1
        return stopResult
    }

    func cancelRecording() {
        cancelCalls += 1
    }
}

@MainActor
struct VoiceDictationControllerTests {
    private struct OutcomeCase: Sendable, CustomTestStringConvertible {
        let name: String
        let outcome: VoiceTranscriptionOutcome
        let expectedSuccess: String?
        let expectedFailure: VoiceDictationController.Failure?
        let expectedErrorFragment: String?

        var testDescription: String { name }
    }

    nonisolated private static let outcomeCases: [OutcomeCase] = [
        OutcomeCase(
            name: "success trims transcript and deletes temp file",
            outcome: .transcribed("  My spoken reflection.  ", source: .onDevice),
            expectedSuccess: "My spoken reflection.",
            expectedFailure: nil,
            expectedErrorFragment: nil
        ),
        OutcomeCase(
            name: "failed API error deletes temp file",
            outcome: .failed(.unavailable("offline")),
            expectedSuccess: nil,
            expectedFailure: .api(.unavailable("offline")),
            expectedErrorFragment: "Transcription is unavailable"
        ),
        OutcomeCase(
            name: "deferred outcome deletes temp file",
            outcome: .deferredToOutbox,
            expectedSuccess: nil,
            expectedFailure: .unavailable,
            expectedErrorFragment: "Transcription is unavailable"
        ),
        OutcomeCase(
            name: "localOnlyNoCloud deletes temp file",
            outcome: .localOnlyNoCloud,
            expectedSuccess: nil,
            expectedFailure: .localOnlyNoCloud,
            expectedErrorFragment: "On-device speech recognition is unavailable"
        ),
        OutcomeCase(
            name: "empty transcript reports emptyTranscript and deletes temp file",
            outcome: .transcribed("   \n  ", source: .statelessCloud),
            expectedSuccess: nil,
            expectedFailure: .emptyTranscript,
            expectedErrorFragment: "Could not detect speech"
        ),
    ]

    private func makeRecording(name: String = "sample.m4a", in existingDir: URL? = nil) throws -> (
        CompletedVoiceRecording, URL
    ) {
        let dir =
            existingDir
            ?? FileManager.default.temporaryDirectory
            .appending(path: "dictation-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appending(path: name)
        try Data("fake-aac-bytes".utf8).write(to: fileURL)
        let recording = CompletedVoiceRecording(
            noteID: name,
            fileURL: fileURL,
            durationSec: 4,
            sizeBytes: 14,
            waveformPeaks: [0.5],
            createdAt: .now
        )
        return (recording, dir)
    }

    @Test(arguments: Self.outcomeCases)
    private func deletesTemporaryAudioFileAcrossOutcomes(_ testCase: OutcomeCase) async throws {
        let (recording, dir) = try makeRecording()
        defer { try? FileManager.default.removeItem(at: dir) }

        let controller = VoiceDictationController(audioDirectory: dir)
        var capturedResult: Result<String, VoiceDictationController.Failure>?
        let task = controller.processCompletedRecording(
            recording,
            transcribe: { _, _ in testCase.outcome },
            onResult: { capturedResult = $0 }
        )
        await task.value

        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path) == false)
        #expect(controller.state == .idle)
        if let expectedSuccess = testCase.expectedSuccess {
            #expect(capturedResult == .success(expectedSuccess))
            #expect(controller.errorMessage == nil)
        } else if let expectedFailure = testCase.expectedFailure {
            #expect(capturedResult == .failure(expectedFailure))
            let fragment = try #require(testCase.expectedErrorFragment)
            #expect(controller.errorMessage?.localizedStandardContains(fragment) == true)
            controller.clearError()
            #expect(controller.errorMessage == nil)
        }
    }

    @Test
    func cancelRemovesTemporaryFileAndSuppressesLateResult() async throws {
        let (recording, dir) = try makeRecording()
        defer { try? FileManager.default.removeItem(at: dir) }

        let controller = VoiceDictationController(audioDirectory: dir)
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseCont.yield()
            releaseCont.finish()
        }

        var resultCount = 0
        let task = controller.processCompletedRecording(
            recording,
            transcribe: { _, _ in
                startedCont.yield()
                startedCont.finish()
                for await _ in releaseStream { break }
                return .transcribed("Late text", source: .statelessCloud)
            },
            onResult: { _ in resultCount += 1 }
        )

        for await _ in startedStream { break }
        controller.cancel()

        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path) == false)
        #expect(controller.state == .idle)

        releaseCont.yield()
        releaseCont.finish()
        await task.value

        #expect(resultCount == 0)
    }

    @Test
    func overlappingProcessCompletedRecordingIsolatesDistinctAndSameFiles() async throws {
        let (first, dir) = try makeRecording(name: "first.m4a")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (second, _) = try makeRecording(name: "second.m4a", in: dir)

        let controller = VoiceDictationController(audioDirectory: dir)
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseFirst, releaseFirstCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseFirstCont.yield()
            releaseFirstCont.finish()
        }

        var results: [String] = []
        let firstTask = controller.processCompletedRecording(
            first,
            transcribe: { _, _ in
                startedCont.yield()
                startedCont.finish()
                for await _ in releaseFirst { break }
                return .failed(.unavailable("stale error"))
            },
            onResult: { _ in results.append("first") }
        )
        for await _ in startedStream { break }

        let secondTask = controller.processCompletedRecording(
            second,
            transcribe: { _, _ in .transcribed("Second transcript", source: .onDevice) },
            onResult: { result in
                if case let .success(text) = result {
                    results.append(text)
                }
            }
        )
        #expect(FileManager.default.fileExists(atPath: first.fileURL.path) == false)
        await secondTask.value
        releaseFirstCont.yield()
        releaseFirstCont.finish()
        await firstTask.value

        #expect(results == ["Second transcript"])
        #expect(controller.errorMessage == nil)
        #expect(controller.state == .idle)

        // Same URL passed to overlapping calls keeps the file alive for the replacement call.
        let (shared, _) = try makeRecording(name: "shared.m4a", in: dir)
        let (sharedStarted, sharedStartedCont) = AsyncStream<Void>.makeStream()
        let (releaseShared, releaseSharedCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseSharedCont.yield()
            releaseSharedCont.finish()
        }
        let staleShared = controller.processCompletedRecording(
            shared,
            transcribe: { _, _ in
                sharedStartedCont.yield()
                sharedStartedCont.finish()
                for await _ in releaseShared { break }
                return .deferredToOutbox
            },
            onResult: { _ in results.append("stale-shared") }
        )
        for await _ in sharedStarted { break }

        var sharedExistsDuringReplacement = false
        let replacementShared = controller.processCompletedRecording(
            shared,
            transcribe: { url, _ in
                sharedExistsDuringReplacement = FileManager.default.fileExists(atPath: url.path)
                return .transcribed("Fresh", source: .onDevice)
            },
            onResult: { result in
                if case let .success(text) = result {
                    results.append(text)
                }
            }
        )
        await replacementShared.value
        releaseSharedCont.yield()
        releaseSharedCont.finish()
        await staleShared.value

        #expect(sharedExistsDuringReplacement)
        #expect(FileManager.default.fileExists(atPath: shared.fileURL.path) == false)
        #expect(results == ["Second transcript", "Fresh"])
    }

    @Test
    func startStopAutoFinalizeAndCancelSerializationWorkWithRecorderSeam() async throws {
        let (autoRec, dir) = try makeRecording(name: "autofinalize.m4a")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = StubVoiceDictationRecorder()
        let controller = VoiceDictationController(recorder: recorder)

        // Failure to start surfaces recorder error and remains idle.
        recorder.startResult = false
        recorder.errorMessage = "Mic denied."
        let failedStart = await controller.startRecording(
            transcribe: { _, _ in .deferredToOutbox },
            onResult: { _ in }
        )
        #expect(failedStart == false)
        #expect(controller.state == .idle)
        #expect(controller.errorMessage == "Mic denied.")

        // Cancel while startRecording is suspended keeps isStarting true until start exits.
        let (enteredStart, enteredStartCont) = AsyncStream<Void>.makeStream()
        let (releaseStart, releaseStartCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseStartCont.yield()
            releaseStartCont.finish()
        }
        recorder.startResult = true
        recorder.errorMessage = nil
        recorder.startHook = {
            enteredStartCont.yield()
            enteredStartCont.finish()
            for await _ in releaseStart { break }
        }
        let firstStartTask = Task {
            await controller.startRecording(
                transcribe: { _, _ in .transcribed("stale", source: .onDevice) },
                onResult: { _ in }
            )
        }
        for await _ in enteredStart { break }

        // Clear startHook before cancel() so a regression in isStarting fails instead of blocking.
        recorder.startHook = nil
        controller.cancel()
        let concurrentStart = await controller.startRecording(
            transcribe: { _, _ in .transcribed("overlap", source: .onDevice) },
            onResult: { _ in }
        )
        #expect(concurrentStart == false)
        #expect(recorder.startCalls == 2)

        releaseStartCont.yield()
        releaseStartCont.finish()
        let firstStartResult = await firstStartTask.value
        #expect(firstStartResult == false)
        #expect(recorder.cancelCalls == 2)
        #expect(controller.state == .idle)

        // stopAndTranscribe when stopResult is nil returns idle with recorder error.
        let started = await controller.startRecording(
            transcribe: { _, _ in .transcribed("Captured", source: .onDevice) },
            onResult: { _ in }
        )
        #expect(started)
        #expect(controller.state == .recording)

        recorder.stopResult = nil
        recorder.errorMessage = "Empty recording."
        controller.stopAndTranscribe()
        #expect(controller.state == .idle)
        #expect(controller.errorMessage == "Empty recording.")

        // Auto-finalize while idle deletes stray recording immediately.
        let (stray, _) = try makeRecording(name: "stray.m4a", in: dir)
        recorder.onAutoFinalize?(stray)
        #expect(FileManager.default.fileExists(atPath: stray.fileURL.path) == false)

        // Auto-finalize while recording transcribes once, deletes file, and returns idle.
        let (autoStream, autoCont) = AsyncStream<String>.makeStream()
        let startedForAuto = await controller.startRecording(
            transcribe: { _, _ in .transcribed("Auto captured", source: .onDevice) },
            onResult: { result in
                if case let .success(text) = result {
                    autoCont.yield(text)
                }
                autoCont.finish()
            }
        )
        try #require(startedForAuto)
        try #require(controller.state == .recording)
        recorder.onAutoFinalize?(autoRec)
        var autoCaptured: String?
        for await text in autoStream {
            autoCaptured = text
        }
        #expect(autoCaptured == "Auto captured")
        #expect(controller.state == .idle)
        #expect(FileManager.default.fileExists(atPath: autoRec.fileURL.path) == false)

        // Normal stop handoff cleans up the recording file without polling.
        let (finalRec, _) = try makeRecording(name: "handoff.m4a", in: dir)
        recorder.stopResult = finalRec
        let (handoffStream, handoffCont) = AsyncStream<String>.makeStream()
        let restart = await controller.startRecording(
            transcribe: { _, _ in .transcribed("Handoff", source: .onDevice) },
            onResult: { result in
                if case let .success(text) = result {
                    handoffCont.yield(text)
                }
                handoffCont.finish()
            }
        )
        #expect(restart)
        controller.stopAndTranscribe()
        var captured: String?
        for await text in handoffStream {
            captured = text
        }
        #expect(captured == "Handoff")
        #expect(controller.state == .idle)
        #expect(FileManager.default.fileExists(atPath: finalRec.fileURL.path) == false)
    }

    @Test
    func isolatedDeinitCancelsRecorderAndRemovesActiveFile() async throws {
        let (recording, dir) = try makeRecording(name: "deinit.m4a")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = StubVoiceDictationRecorder()
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        defer {
            releaseCont.yield()
            releaseCont.finish()
        }

        do {
            let controller = VoiceDictationController(recorder: recorder)
            _ = controller.processCompletedRecording(
                recording,
                transcribe: { _, _ in
                    startedCont.yield()
                    startedCont.finish()
                    for await _ in releaseStream { break }
                    return .transcribed("Late", source: .onDevice)
                },
                onResult: { _ in }
            )
            for await _ in startedStream { break }
        }

        #expect(recorder.cancelCalls >= 1)
        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path) == false)
        releaseCont.yield()
        releaseCont.finish()
    }
}
