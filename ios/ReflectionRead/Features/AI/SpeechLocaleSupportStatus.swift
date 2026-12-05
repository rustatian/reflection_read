import Foundation

enum SpeechLocaleSupportStatus: Sendable, Equatable {
    case supported(localeName: String, isInstalled: Bool)
    case unsupported(localeName: String)
    case unavailable

    var isSupported: Bool {
        if case .supported = self {
            return true
        }
        return false
    }

    var caption: String {
        switch self {
        case let .supported(localeName, true):
            "0 MB app download via Apple SpeechAnalyzer. Ready on this iPhone for \(localeName)."
        case let .supported(localeName, false):
            "0 MB app download via Apple SpeechAnalyzer. Supported for \(localeName); iOS downloads speech assets on first use."
        case let .unsupported(localeName):
            "\(localeName) is not supported on-device by iOS yet. Voice notes will use ephemeral EU cloud transcription when Cloud AI is enabled."
        case .unavailable:
            "On-device Apple SpeechAnalyzer is unavailable on this device. Voice notes will use ephemeral EU cloud transcription when Cloud AI is enabled."
        }
    }
}
