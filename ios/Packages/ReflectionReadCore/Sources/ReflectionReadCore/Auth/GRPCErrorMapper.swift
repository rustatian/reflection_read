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
}
