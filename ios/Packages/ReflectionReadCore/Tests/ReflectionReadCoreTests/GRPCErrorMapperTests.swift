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

    struct QuotaErrorCase: Sendable, CustomTestStringConvertible {
        let name: String
        let error: APIError
        let expectedQuota: Bool
        let expectedRetryable: Bool

        var testDescription: String { name }
    }

    private static let quotaCases: [QuotaErrorCase] = [
        QuotaErrorCase(
            name: "monthly voice quota error is non-retryable quota exceeded",
            error: .resourceExhausted("monthly ai quota exceeded: monthly voice transcription limit reached"),
            expectedQuota: true,
            expectedRetryable: false
        ),
        QuotaErrorCase(
            name: "monthly reflection quota error is non-retryable quota exceeded",
            error: .resourceExhausted("monthly ai quota exceeded: monthly reflection limit reached"),
            expectedQuota: true,
            expectedRetryable: false
        ),
        QuotaErrorCase(
            name: "monthly insight quota error is non-retryable quota exceeded",
            error: .resourceExhausted("monthly ai quota exceeded: monthly insight quota reached"),
            expectedQuota: true,
            expectedRetryable: false
        ),
        QuotaErrorCase(
            name: "monthly note chat quota error is non-retryable quota exceeded",
            error: .resourceExhausted("monthly ai quota exceeded: monthly note chat quota reached"),
            expectedQuota: true,
            expectedRetryable: false
        ),
        QuotaErrorCase(
            name: "60s reflection cooldown remains retryable and not monthly quota",
            error: .resourceExhausted("please wait before generating another reflection"),
            expectedQuota: false,
            expectedRetryable: true
        ),
        QuotaErrorCase(
            name: "transient unavailable error is retryable and not quota",
            error: .unavailable("upstream timeout"),
            expectedQuota: false,
            expectedRetryable: true
        ),
    ]

    @Test(arguments: quotaCases)
    func classifiesMonthlyQuotaVsRetryableErrors(_ testCase: QuotaErrorCase) {
        #expect(testCase.error.isMonthlyQuotaExceeded == testCase.expectedQuota)
        #expect(testCase.error.isRetryable == testCase.expectedRetryable)
    }
}
