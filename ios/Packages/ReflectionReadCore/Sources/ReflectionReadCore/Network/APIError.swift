import Foundation

public enum APIError: Error, Sendable, Equatable, LocalizedError {
    case unauthenticated
    case consentRequired
    case proRequired(String)
    case invalidArgument(String)
    case notFound(String)
    case alreadyExists(String)
    case failedPrecondition(String)
    case resourceExhausted(String)
    case cancelled
    case unavailable(String)
    case mediaTransferFailed(Int)
    case localStorageFailed(String)

    public init(_ authError: AuthError) {
        switch authError {
        case .unauthenticated:
            self = .unauthenticated
        case .invalidEndpoint:
            self = .invalidArgument(authError.localizedDescription)
        case let .invalidRequest(message):
            self = .invalidArgument(message)
        case .invalidNonce:
            self = .invalidArgument(authError.localizedDescription)
        case .missingGoogleClientID:
            self = .invalidArgument(authError.localizedDescription)
        case .cancelled:
            self = .cancelled
        case let .unavailable(message):
            self = .unavailable(message)
        case let .keychainFailure(status):
            self = .localStorageFailed("Keychain storage failed with status \(status).")
        }
    }

    public var isMonthlyQuotaExceeded: Bool {
        guard case let .resourceExhausted(message) = self else {
            return false
        }
        return message.localizedCaseInsensitiveContains("monthly")
            && (message.localizedCaseInsensitiveContains("quota")
                || message.localizedCaseInsensitiveContains("limit"))
    }

    public var isStorageQuotaExceeded: Bool {
        guard case let .resourceExhausted(message) = self else {
            return false
        }
        return message.localizedCaseInsensitiveContains("storage quota")
    }

    public var isRetryable: Bool {
        switch self {
        case .unavailable:
            true
        case .resourceExhausted:
            !isMonthlyQuotaExceeded && !isStorageQuotaExceeded
        case let .mediaTransferFailed(statusCode):
            statusCode == 408 || statusCode == 429 || statusCode >= 500
        case .unauthenticated, .consentRequired, .proRequired, .invalidArgument, .notFound, .alreadyExists,
            .failedPrecondition, .cancelled, .localStorageFailed:
            false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unauthenticated:
            "Your session expired. Sign in again to continue."
        case .consentRequired:
            "AI consent is required before using cloud transcription or reflections."
        case let .proRequired(message),
            let .invalidArgument(message),
            let .notFound(message),
            let .alreadyExists(message),
            let .failedPrecondition(message),
            let .resourceExhausted(message),
            let .unavailable(message),
            let .localStorageFailed(message):
            message
        case .cancelled:
            "The request was cancelled."
        case let .mediaTransferFailed(statusCode):
            "Media transfer failed with HTTP status \(statusCode)."
        }
    }
}
