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
            "This iPhone can transcribe \(localeName) without an internet connection."
        case let .supported(localeName, false):
            "This iPhone downloads the speech files for \(localeName) the first time you use transcription."
        case let .unsupported(localeName):
            "This iPhone cannot transcribe \(localeName) offline. Cloud AI can transcribe voice notes if you turn it on."
        case .unavailable:
            "This iPhone cannot transcribe voice notes offline. Cloud AI can transcribe them if you turn it on."
        }
    }
}
