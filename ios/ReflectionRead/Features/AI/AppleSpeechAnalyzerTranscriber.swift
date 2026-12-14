@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

struct AppleSpeechAnalyzerTranscriber: OnDeviceSpeechTranscribing {
    static let shared = AppleSpeechAnalyzerTranscriber()

    func checkSupport(for locale: Locale = .current) async -> SpeechLocaleSupportStatus {
        let localeName = Self.displayName(for: locale)
        guard SpeechTranscriber.isAvailable else {
            return .unavailable
        }
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unsupported(localeName: localeName)
        }
        let transcriber = SpeechTranscriber(locale: supportedLocale, preset: .transcription)
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return .supported(localeName: localeName, isInstalled: true)
        case .supported, .downloading:
            return .supported(localeName: localeName, isInstalled: false)
        case .unsupported:
            return .unsupported(localeName: localeName)
        @unknown default:
            return .unavailable
        }
    }

    func transcribeFile(
        at audioURL: URL,
        locale: Locale = .current,
        contextualTerms: [String] = []
    ) async throws -> String? {
        guard SpeechTranscriber.isAvailable else {
            return nil
        }
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return nil
        }

        let transcriber = SpeechTranscriber(locale: supportedLocale, preset: .transcription)
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        guard assetStatus != .unsupported else {
            return nil
        }

        try Task.checkCancellation()
        if assetStatus == .supported || assetStatus == .downloading {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        try Task.checkCancellation()

        let audioFile = try AVAudioFile(forReading: audioURL)
        let context = AnalysisContext()
        let cleanedTerms =
            contextualTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedTerms.isEmpty {
            context.contextualStrings[.general] = cleanedTerms
        }

        let analyzer = try await SpeechAnalyzer(
            inputAudioFile: audioFile,
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse),
            analysisContext: context,
            finishAfterFile: true
        )

        let segments: [String] = try await withTaskCancellationHandler {
            var collected: [String] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                if result.isFinal {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        collected.append(text)
                    }
                }
            }
            return collected
        } onCancel: {
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }

        let transcript = segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return transcript.isEmpty ? nil : transcript
    }

    private static func displayName(for locale: Locale) -> String {
        locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}
