import Foundation
@testable import ReflectionRead

struct SuspendingOnDeviceSpeech: OnDeviceSpeechTranscribing, Sendable {
    private let enteredStream: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let releaseStream: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation
    private let outcome: Result<String?, any Error>

    init(outcome: Result<String?, any Error> = .success(nil)) {
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        self.enteredStream = enteredStream
        self.enteredContinuation = enteredContinuation
        self.releaseStream = releaseStream
        self.releaseContinuation = releaseContinuation
        self.outcome = outcome
    }

    func checkSupport(for locale: Locale) async -> SpeechLocaleSupportStatus {
        .supported(localeName: locale.identifier, isInstalled: true)
    }

    func transcribeFile(
        at audioURL: URL,
        locale: Locale,
        contextualTerms: [String]
    ) async throws -> String? {
        enteredContinuation.yield()
        enteredContinuation.finish()
        for await _ in releaseStream { break }
        return try outcome.get()
    }

    func waitUntilStarted() async {
        for await _ in enteredStream { break }
    }

    func release() {
        releaseContinuation.yield()
        releaseContinuation.finish()
    }
}
