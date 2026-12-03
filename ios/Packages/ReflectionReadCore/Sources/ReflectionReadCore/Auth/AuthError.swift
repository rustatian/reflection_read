import Foundation

public enum AuthError: Error, Sendable, Equatable, LocalizedError {
    case unauthenticated
    case consentRequired
    case invalidEndpoint
    case invalidRequest(String)
    case invalidNonce
    case missingGoogleClientID
    case cancelled
    case unavailable(String)
    case keychainFailure(Int32)

    public var errorDescription: String? {
        switch self {
        case .unauthenticated:
            "Your session expired. Sign in again to continue."
        case .consentRequired:
            "AI consent is required before using cloud transcription or reflections."
        case .invalidEndpoint:
            "The API server address is not configured correctly."
        case let .invalidRequest(message):
            message
        case .invalidNonce:
            "Could not create a secure sign-in nonce."
        case .missingGoogleClientID:
            "Google Sign-In is not configured in this build."
        case .cancelled:
            "The request was cancelled."
        case let .unavailable(message):
            message
        case let .keychainFailure(status):
            "Keychain storage failed with status \(status)."
        }
    }
}
