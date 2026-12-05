import ReflectionReadCore

enum VoiceTranscriptionOutcome: Sendable, Equatable {
    case transcribed(String, source: VoiceTranscriptionSource)
    case deferredToOutbox
    case localOnlyNoCloud
    case failed(APIError)
}
