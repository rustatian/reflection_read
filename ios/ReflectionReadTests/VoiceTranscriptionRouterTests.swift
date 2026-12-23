import Foundation
import ReflectionReadCore
import Synchronization
import Testing
@testable import ReflectionRead

private final class StubOnDeviceSpeech: OnDeviceSpeechTranscribing, Sendable {
    private let result: Result<String?, Error>
    private let callCount = Mutex(0)

    init(result: Result<String?, Error>) {
        self.result = result
    }

    var invocations: Int {
        callCount.withLock { $0 }
    }

    func checkSupport(for locale: Locale) async -> SpeechLocaleSupportStatus {
        .supported(localeName: locale.identifier, isInstalled: true)
    }

    func transcribeFile(
        at audioURL: URL,
        locale: Locale,
        contextualTerms: [String]
    ) async throws -> String? {
        callCount.withLock { $0 += 1 }
        return try result.get()
    }
}

private final class StubCloudAI: AiAPIClientProtocol, Sendable {
    private let transcribeResult: Result<String, APIError>
    private let state = Mutex<(calls: Int, lastInput: TranscribeAudioInput?)>((0, nil))

    init(transcribeResult: Result<String, APIError>) {
        self.transcribeResult = transcribeResult
    }

    var invocations: Int {
        state.withLock { $0.calls }
    }

    var lastInput: TranscribeAudioInput? {
        state.withLock { $0.lastInput }
    }

    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        state.withLock {
            $0.calls += 1
            $0.lastInput = input
        }
        return try transcribeResult.get()
    }

    func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult {
        throw .unavailable("unused in test")
    }

    func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String {
        throw .unavailable("unused in test")
    }

    func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
        []
    }

    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        throw .unavailable("unused in test")
    }

    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        throw .unavailable("unused in test")
    }

    func generateReflectQuestion(_ input: GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult
    {
        throw .unavailable("unused in test")
    }
}

@Suite("VoiceTranscriptionRouter Privacy Toggle and Fallback Routing")
struct VoiceTranscriptionRouterTests {
    private func makeTempAudioFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-router-\(UUID().uuidString).m4a")
        try Data("fake-m4a-audio".utf8).write(to: url)
        return url
    }

    @Test("Prefer on-device uses Apple SpeechAnalyzer and skips cloud even with Cloud AI off")
    func preferOnDeviceSkipsCloudWhenSupported() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success("On-device English transcript."))
        let cloud = StubCloudAI(transcribeResult: .success("Cloud transcript."))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 18,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: true,
            allowCloudAI: false,
            locale: Locale(identifier: "en_US")
        )

        #expect(outcome == .transcribed("On-device English transcript.", source: .onDevice))
        #expect(speech.invocations == 1)
        #expect(cloud.invocations == 0)
    }

    @Test("Unsupported locale like Polish falls back to stateless EU cloud transcription")
    func unsupportedPolishFallsBackToStatelessCloud() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let cloud = StubCloudAI(transcribeResult: .success("Krótka notatka głosowa."))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 22,
            bookTitle: "Atomowe nawyki",
            bookAuthor: "James Clear",
            preferOnDevice: true,
            allowCloudAI: true,
            locale: Locale(identifier: "pl_PL")
        )

        #expect(outcome == .transcribed("Krótka notatka głosowa.", source: .statelessCloud))
        #expect(speech.invocations == 1)
        #expect(cloud.invocations == 1)
    }

    @Test("Prefer on-device OFF sends directly to stateless EU cloud without invoking SpeechAnalyzer")
    func preferOnDeviceOffUsesStatelessCloud() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success("Unused"))
        let cloud = StubCloudAI(transcribeResult: .success("Cloud transcript."))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 15,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )

        #expect(outcome == .transcribed("Cloud transcript.", source: .statelessCloud))
        #expect(speech.invocations == 0)
        #expect(cloud.invocations == 1)
    }

    @Test("Transient network error defers cleanly to outbox without losing audio")
    func networkUnavailableDefersToOutbox() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let cloud = StubCloudAI(transcribeResult: .failure(.unavailable("Offline")))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 30,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )

        #expect(outcome == .deferredToOutbox)
    }

    @Test("Cloud AI disabled and unsupported locale stays local without calling cloud")
    func cloudDisabledStaysLocal() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let cloud = StubCloudAI(transcribeResult: .success("Should not be called"))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 12,
            bookTitle: "Esencjalista",
            bookAuthor: "Greg McKeown",
            preferOnDevice: true,
            allowCloudAI: false,
            locale: Locale(identifier: "pl_PL")
        )

        #expect(outcome == .localOnlyNoCloud)
        #expect(cloud.invocations == 0)
    }

    @Test("CancellationError from on-device speech defers to outbox without calling cloud")
    func cancellationDoesNotFallBackToCloud() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .failure(CancellationError()))
        let cloud = StubCloudAI(transcribeResult: .success("Should not be called"))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let outcome = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 10,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: true,
            allowCloudAI: true
        )

        #expect(outcome == .deferredToOutbox)
        #expect(cloud.invocations == 0)
    }

    @Test("Missing or oversized audio file defers cleanly without invoking cloud")
    func missingAndOversizedFilesDeferToOutbox() async throws {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).m4a")
        let oversizedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("oversized-\(UUID().uuidString).m4a")
        try Data(repeating: 0x01, count: 2 * 1024 * 1024 + 1).write(to: oversizedURL)
        defer { try? FileManager.default.removeItem(at: oversizedURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let cloud = StubCloudAI(transcribeResult: .success("Unused"))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        let missingOutcome = await router.transcribe(
            audioURL: missingURL,
            durationSeconds: 12,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )
        let oversizedOutcome = await router.transcribe(
            audioURL: oversizedURL,
            durationSeconds: 12,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )

        #expect(missingOutcome == .deferredToOutbox)
        #expect(oversizedOutcome == .deferredToOutbox)
        #expect(cloud.invocations == 0)
    }

    @Test("Consent required and monthly quota failures pass through as failed outcomes")
    func consentAndQuotaErrorsPassThrough() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let consentRouter = VoiceTranscriptionRouter(
            onDeviceSpeech: speech,
            cloudAI: StubCloudAI(transcribeResult: .failure(.consentRequired))
        )
        let quotaRouter = VoiceTranscriptionRouter(
            onDeviceSpeech: speech,
            cloudAI: StubCloudAI(transcribeResult: .failure(.resourceExhausted("monthly voice limit reached")))
        )

        let consentOutcome = await consentRouter.transcribe(
            audioURL: audioURL,
            durationSeconds: 10,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )
        let quotaOutcome = await quotaRouter.transcribe(
            audioURL: audioURL,
            durationSeconds: 10,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )

        #expect(consentOutcome == .failed(.consentRequired))
        #expect(quotaOutcome == .failed(.resourceExhausted("monthly voice limit reached")))
    }

    @Test("Clamps durationSeconds to 1...300 before calling stateless cloud transcription")
    func clampsDurationSeconds() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let speech = StubOnDeviceSpeech(result: .success(nil))
        let cloud = StubCloudAI(transcribeResult: .success("Transcript"))
        let router = VoiceTranscriptionRouter(onDeviceSpeech: speech, cloudAI: cloud)

        _ = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 0,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )
        #expect(cloud.lastInput?.durationSeconds == 1)

        _ = await router.transcribe(
            audioURL: audioURL,
            durationSeconds: 999,
            bookTitle: "DDIA",
            bookAuthor: "Martin Kleppmann",
            preferOnDevice: false,
            allowCloudAI: true
        )
        #expect(cloud.lastInput?.durationSeconds == 300)
    }

    @Test("Rechecks beforeCloudFallback and task cancellation before cloud fallback", .timeLimit(.minutes(1)))
    func rechecksFallbackGuardAndCancellationAfterLocalSpeech() async throws {
        let audioURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        // 1. Permissive beforeCloudFallback allows cloud fallback once.
        let allowedSpeech = SuspendingOnDeviceSpeech()
        defer { allowedSpeech.release() }
        let allowedCloud = StubCloudAI(transcribeResult: .success("Cloud fallback."))
        let allowedRouter = VoiceTranscriptionRouter(onDeviceSpeech: allowedSpeech, cloudAI: allowedCloud)
        let allowedTask = Task {
            await allowedRouter.transcribe(
                audioURL: audioURL,
                durationSeconds: 10,
                bookTitle: "DDIA",
                bookAuthor: "Martin Kleppmann",
                preferOnDevice: true,
                allowCloudAI: true,
                beforeCloudFallback: { nil }
            )
        }
        await allowedSpeech.waitUntilStarted()
        allowedSpeech.release()
        #expect(await allowedTask.value == .transcribed("Cloud fallback.", source: .statelessCloud))
        #expect(allowedCloud.invocations == 1)

        // 2. Blocking beforeCloudFallback after nil local result blocks cloud fallback.
        let blockedSpeech = SuspendingOnDeviceSpeech()
        defer { blockedSpeech.release() }
        let cloud = StubCloudAI(transcribeResult: .success("Should not be called"))
        let blockedRouter = VoiceTranscriptionRouter(onDeviceSpeech: blockedSpeech, cloudAI: cloud)
        let allowFallback = Mutex(true)
        let blockedTask = Task {
            await blockedRouter.transcribe(
                audioURL: audioURL,
                durationSeconds: 10,
                bookTitle: "DDIA",
                bookAuthor: "Martin Kleppmann",
                preferOnDevice: true,
                allowCloudAI: true,
                beforeCloudFallback: {
                    allowFallback.withLock { $0 } ? nil : .localOnlyNoCloud
                }
            )
        }
        await blockedSpeech.waitUntilStarted()
        allowFallback.withLock { $0 = false }
        blockedSpeech.release()
        #expect(await blockedTask.value == .localOnlyNoCloud)
        #expect(cloud.invocations == 0)

        // 3. Blocking beforeCloudFallback after non-CancellationError throw blocks cloud fallback.
        let throwBlockedSpeech = SuspendingOnDeviceSpeech(outcome: .failure(URLError(.cannotDecodeContentData)))
        defer { throwBlockedSpeech.release() }
        let throwBlockedRouter = VoiceTranscriptionRouter(onDeviceSpeech: throwBlockedSpeech, cloudAI: cloud)
        let throwBlockedTask = Task {
            await throwBlockedRouter.transcribe(
                audioURL: audioURL,
                durationSeconds: 10,
                bookTitle: "DDIA",
                bookAuthor: "Martin Kleppmann",
                preferOnDevice: true,
                allowCloudAI: true,
                beforeCloudFallback: { .localOnlyNoCloud }
            )
        }
        await throwBlockedSpeech.waitUntilStarted()
        throwBlockedSpeech.release()
        #expect(await throwBlockedTask.value == .localOnlyNoCloud)
        #expect(cloud.invocations == 0)

        // 4. Outer task cancellation while suspended returns deferredToOutbox for nil and non-cancellation throws.
        for outcome: Result<String?, any Error> in [.success(nil), .failure(URLError(.cannotDecodeContentData))] {
            let cancelSpeech = SuspendingOnDeviceSpeech(outcome: outcome)
            defer { cancelSpeech.release() }
            let cancelRouter = VoiceTranscriptionRouter(onDeviceSpeech: cancelSpeech, cloudAI: cloud)
            let cancelTask = Task {
                await cancelRouter.transcribe(
                    audioURL: audioURL,
                    durationSeconds: 10,
                    bookTitle: "DDIA",
                    bookAuthor: "Martin Kleppmann",
                    preferOnDevice: true,
                    allowCloudAI: true
                )
            }
            await cancelSpeech.waitUntilStarted()
            cancelTask.cancel()
            cancelSpeech.release()
            #expect(await cancelTask.value == .deferredToOutbox)
            #expect(cloud.invocations == 0)
        }

        // 5. Cancellation inside beforeCloudFallback returns deferredToOutbox without calling cloud.
        let postCallbackSpeech = SuspendingOnDeviceSpeech()
        defer { postCallbackSpeech.release() }
        let postCallbackRouter = VoiceTranscriptionRouter(onDeviceSpeech: postCallbackSpeech, cloudAI: cloud)
        let postCallbackTask = Task {
            await postCallbackRouter.transcribe(
                audioURL: audioURL,
                durationSeconds: 10,
                bookTitle: "DDIA",
                bookAuthor: "Martin Kleppmann",
                preferOnDevice: true,
                allowCloudAI: true,
                beforeCloudFallback: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return nil
                }
            )
        }
        await postCallbackSpeech.waitUntilStarted()
        postCallbackSpeech.release()
        #expect(await postCallbackTask.value == .deferredToOutbox)
        #expect(cloud.invocations == 0)
    }
}
