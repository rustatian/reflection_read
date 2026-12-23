import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

@MainActor
struct VoiceDictationControllerTests {
    private struct OutcomeCase: Sendable, CustomTestStringConvertible {
        let name: String
        let outcome: VoiceTranscriptionOutcome
        let expectedSuccess: String?
        let expectedFailure: VoiceDictationController.Failure?

        var testDescription: String { name }
    }

    nonisolated private static let outcomeCases: [OutcomeCase] = [
        OutcomeCase(
            name: "success trims transcript and deletes temp file",
            outcome: .transcribed("  My spoken reflection.  ", source: .onDevice),
            expectedSuccess: "My spoken reflection.",
            expectedFailure: nil
        ),
        OutcomeCase(
            name: "failed API error deletes temp file",
            outcome: .failed(.unavailable("offline")),
            expectedSuccess: nil,
            expectedFailure: .api(.unavailable("offline"))
        ),
        OutcomeCase(
            name: "deferred outcome deletes temp file",
            outcome: .deferredToOutbox,
            expectedSuccess: nil,
            expectedFailure: .unavailable
        ),
        OutcomeCase(
            name: "localOnlyNoCloud deletes temp file",
            outcome: .localOnlyNoCloud,
            expectedSuccess: nil,
            expectedFailure: .localOnlyNoCloud
        ),
        OutcomeCase(
            name: "empty transcript reports emptyTranscript and deletes temp file",
            outcome: .transcribed("   \n  ", source: .statelessCloud),
            expectedSuccess: nil,
            expectedFailure: .emptyTranscript
        ),
    ]

    private func makeRecording() throws -> (CompletedVoiceRecording, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dictation-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appending(path: "sample.m4a")
        try Data("fake-aac-bytes".utf8).write(to: fileURL)
        let recording = CompletedVoiceRecording(
            noteID: "sample",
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
        } else if let expectedFailure = testCase.expectedFailure {
            #expect(capturedResult == .failure(expectedFailure))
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
}
