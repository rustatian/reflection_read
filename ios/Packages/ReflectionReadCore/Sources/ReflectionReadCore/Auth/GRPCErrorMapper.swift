import GRPCCore

public enum GRPCErrorMapper: Sendable {
    public static func map(_ error: RPCError) -> AuthError {
        let message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)

        switch error.code {
        case .unauthenticated:
            return .unauthenticated
        case .failedPrecondition:
            if message.localizedStandardContains("consent_required") {
                return .consentRequired
            }
            return .unavailable(message.isEmpty ? "The request cannot be completed right now." : message)
        case .invalidArgument:
            return .invalidRequest(message.isEmpty ? "Invalid request." : message)
        case .cancelled:
            return .cancelled
        default:
            return .unavailable(message.isEmpty ? "The service is temporarily unavailable." : message)
        }
    }

    public static func mapAPIError(_ error: RPCError) -> APIError {
        let message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)

        switch error.code {
        case .unauthenticated:
            return .unauthenticated
        case .permissionDenied:
            if message.localizedStandardContains("pro_required") {
                return .proRequired("Reflection Read Pro is required for end-to-end encrypted cloud sync.")
            }
            return .failedPrecondition(message.isEmpty ? "You do not have permission to perform this action." : message)
        case .failedPrecondition:
            if message.localizedStandardContains("consent_required") {
                return .consentRequired
            }
            return .failedPrecondition(message.isEmpty ? "The request cannot be completed right now." : message)
        case .invalidArgument:
            return .invalidArgument(message.isEmpty ? "Invalid request." : message)
        case .notFound:
            return .notFound(message.isEmpty ? "The requested item was not found." : message)
        case .alreadyExists:
            return .alreadyExists(message.isEmpty ? "The item already exists." : message)
        case .resourceExhausted:
            return .resourceExhausted(message.isEmpty ? "Rate or quota limit reached." : message)
        case .cancelled:
            return .cancelled
        default:
            return .unavailable(message.isEmpty ? "The service is temporarily unavailable." : message)
        }
    }
}
