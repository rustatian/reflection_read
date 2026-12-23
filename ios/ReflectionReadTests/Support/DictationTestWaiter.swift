import Foundation
import Observation
@testable import ReflectionRead

@MainActor
func waitUntilDictationIdle(_ dictation: VoiceDictationController) async throws {
    while dictation.state == .transcribing {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            withObservationTracking {
                _ = dictation.state
            } onChange: {
                continuation.finish()
            }
            if dictation.state != .transcribing || Task.isCancelled {
                continuation.finish()
            }
            for await _ in stream { break }
        } onCancel: {
            continuation.finish()
        }
    }
}
