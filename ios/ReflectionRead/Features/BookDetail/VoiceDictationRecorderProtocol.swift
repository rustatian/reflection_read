import Foundation
import Observation

@MainActor
protocol VoiceDictationRecording: AnyObject, Observable {
    var isRecording: Bool { get }
    var elapsedSeconds: Int { get }
    var liveWaveform: [Float] { get }
    var errorMessage: String? { get }
    var onAutoFinalize: (@MainActor (CompletedVoiceRecording) -> Void)? { get set }

    func startRecording() async -> Bool
    func stopAndFinalize() -> CompletedVoiceRecording?
    func cancelRecording()
}
