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

    var caption: LocalizedStringResource {
        switch self {
        case let .supported(localeName, true):
            LocalizedStringResource(
                "This iPhone can transcribe \(localeName) without an internet connection.",
                comment: "Footer shown when offline speech recognition is ready for the device language."
            )
        case let .supported(localeName, false):
            LocalizedStringResource(
                "This iPhone downloads the speech files for \(localeName) the first time you use transcription.",
                comment: "Footer shown when offline speech assets for the device language will download on first use."
            )
        case let .unsupported(localeName):
            LocalizedStringResource(
                "This iPhone cannot transcribe \(localeName) offline. Cloud AI can transcribe voice notes if you turn it on.",
                comment: "Footer shown when offline speech recognition does not support the device language."
            )
        case .unavailable:
            LocalizedStringResource(
                "This iPhone cannot transcribe voice notes offline. Cloud AI can transcribe them if you turn it on.",
                comment: "Footer shown when offline speech recognition is unavailable on the device."
            )
        }
    }
}
