import Foundation
import Observation
@testable import ReflectionRead

@MainActor
@Observable
final class StubVoiceDictationRecorder: VoiceDictationRecording {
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
        return startResult
    }

    func stopAndFinalize() -> CompletedVoiceRecording? {
        stopCalls += 1
        return stopResult
    }

    func cancelRecording() {
        cancelCalls += 1
    }
}
