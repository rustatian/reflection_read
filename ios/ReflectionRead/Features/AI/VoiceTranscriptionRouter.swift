import Foundation
import ReflectionReadCore

struct VoiceTranscriptionRouter: Sendable {
    private static let maxInlineVoiceBytes = 2 * 1024 * 1024

    let onDeviceSpeech: any OnDeviceSpeechTranscribing
    let cloudAI: (any AiAPIClientProtocol)?

    init(
        onDeviceSpeech: any OnDeviceSpeechTranscribing = AppleSpeechAnalyzerTranscriber.shared,
        cloudAI: (any AiAPIClientProtocol)?
    ) {
        self.onDeviceSpeech = onDeviceSpeech
        self.cloudAI = cloudAI
    }

    func transcribe(
        audioURL: URL,
        durationSeconds: Int,
        bookTitle: String,
        bookAuthor: String,
        preferOnDevice: Bool,
        allowCloudAI: Bool,
        locale: Locale = .current,
        beforeCloudFallback: (@MainActor @Sendable () -> VoiceTranscriptionOutcome?)? = nil
    ) async -> VoiceTranscriptionOutcome {
        if preferOnDevice {
            do {
                if let transcript = try await onDeviceSpeech.transcribeFile(
                    at: audioURL,
                    locale: locale,
                    contextualTerms: [bookTitle, bookAuthor]
                ) {
                    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return .transcribed(trimmed, source: .onDevice)
                    }
                }
            } catch is CancellationError {
                return .deferredToOutbox
            } catch {
                // Fall through to post-local cancellation, consent, and access checks.
            }
        }

        guard !Task.isCancelled else {
            return .deferredToOutbox
        }

        guard allowCloudAI else {
            return .localOnlyNoCloud
        }

        if let beforeCloudFallback, let blockedOutcome = await beforeCloudFallback() {
            return blockedOutcome
        }

        guard !Task.isCancelled else {
            return .deferredToOutbox
        }

        guard let cloudAI else {
            return .deferredToOutbox
        }

        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioURL)
        } catch {
            return .deferredToOutbox
        }
        guard !audioData.isEmpty && audioData.count <= Self.maxInlineVoiceBytes else {
            return .deferredToOutbox
        }

        do {
            let input = TranscribeAudioInput(
                audioData: audioData,
                contentType: "audio/mp4",
                durationSeconds: Int32(max(1, min(durationSeconds, 300))),
                bookTitle: bookTitle,
                bookAuthor: bookAuthor
            )
            let transcript = try await cloudAI.transcribeAudio(input)
            return .transcribed(transcript, source: .statelessCloud)
        } catch .unavailable, .cancelled {
            return .deferredToOutbox
        } catch let apiError {
            return .failed(apiError)
        }
    }
}
