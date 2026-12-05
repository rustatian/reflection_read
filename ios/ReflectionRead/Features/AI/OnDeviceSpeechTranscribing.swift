import Foundation

protocol OnDeviceSpeechTranscribing: Sendable {
    func checkSupport(for locale: Locale) async -> SpeechLocaleSupportStatus
    func transcribeFile(
        at audioURL: URL,
        locale: Locale,
        contextualTerms: [String]
    ) async throws -> String?
}
