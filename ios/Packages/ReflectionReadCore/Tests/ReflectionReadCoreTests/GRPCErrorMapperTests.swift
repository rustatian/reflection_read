import GRPCCore
import ReflectionReadCore
import Testing

struct GRPCErrorMapperTests {
    struct MappingCase: Sendable, CustomTestStringConvertible {
        let name: String
        let code: RPCError.Code
        let message: String
        let expected: AuthError

        var testDescription: String { name }
    }

    // Mirrors error codes produced by backend/internal/auth/connect.go and backend/internal/me/interceptor.go.
    private static let cases: [MappingCase] = [
        MappingCase(
            name: "unauthenticated maps to session expired",
            code: .unauthenticated,
            message: "authentication required",
            expected: .unauthenticated
        ),
        MappingCase(
            name: "failed precondition consent_required maps to consentRequired",
            code: .failedPrecondition,
            message: "consent_required",
            expected: .consentRequired
        ),
        MappingCase(
            name: "failed precondition with wrapped consent_required maps to consentRequired",
            code: .failedPrecondition,
            message: "failed_precondition: consent_required",
            expected: .consentRequired
        ),
        MappingCase(
            name: "other failed precondition maps to unavailable",
            code: .failedPrecondition,
            message: "account state mismatch",
            expected: .unavailable("account state mismatch")
        ),
        MappingCase(
            name: "invalid argument maps to invalidRequest",
            code: .invalidArgument,
            message: "nonce must be between 8 and 256 characters",
            expected: .invalidRequest("nonce must be between 8 and 256 characters")
        ),
        MappingCase(
            name: "cancelled maps to cancelled",
            code: .cancelled,
            message: "request cancelled",
            expected: .cancelled
        ),
        MappingCase(
            name: "unavailable maps to unavailable with message",
            code: .unavailable,
            message: "authentication service is temporarily unavailable",
            expected: .unavailable("authentication service is temporarily unavailable")
        ),
    ]

    @Test(arguments: cases)
    func mapsRPCErrors(_ testCase: MappingCase) {
        let rpcError = RPCError(code: testCase.code, message: testCase.message)
        #expect(GRPCErrorMapper.map(rpcError) == testCase.expected)
    }
}
