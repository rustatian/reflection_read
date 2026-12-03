import Foundation
import GRPCCore
import ReflectionReadCore
import Testing

struct WireContractTests {
    struct APIErrorCase: Sendable, CustomTestStringConvertible {
        let name: String
        let code: RPCError.Code
        let message: String
        let expected: APIError

        var testDescription: String { name }
    }

    struct BookMaskCase: Sendable, CustomTestStringConvertible {
        let name: String
        let mutation: UpdateBookMutation
        let expectedPaths: [String]

        var testDescription: String { name }
    }

    struct ActionMaskCase: Sendable, CustomTestStringConvertible {
        let name: String
        let mutation: UpdateActionMutation
        let expectedPaths: [String]

        var testDescription: String { name }
    }

    struct MeMaskCase: Sendable, CustomTestStringConvertible {
        let name: String
        let mutation: UpdateMeMutation
        let expectedPaths: [String]

        var testDescription: String { name }
    }

    private static let errorCases: [APIErrorCase] = [
        APIErrorCase(name: "unauthenticated", code: .unauthenticated, message: "auth required", expected: .unauthenticated),
        APIErrorCase(name: "consent required", code: .failedPrecondition, message: "consent_required", expected: .consentRequired),
        APIErrorCase(name: "invalid argument", code: .invalidArgument, message: "bad uuid", expected: .invalidArgument("bad uuid")),
        APIErrorCase(name: "not found", code: .notFound, message: "book not found", expected: .notFound("book not found")),
        APIErrorCase(name: "already exists idempotency conflict", code: .alreadyExists, message: "conflict", expected: .alreadyExists("conflict")),
        APIErrorCase(name: "resource exhausted quota", code: .resourceExhausted, message: "quota reached", expected: .resourceExhausted("quota reached")),
        APIErrorCase(name: "cancelled", code: .cancelled, message: "cancelled", expected: .cancelled),
        APIErrorCase(name: "unavailable", code: .unavailable, message: "daily cap", expected: .unavailable("daily cap")),
    ]

    // Mirrors snake_case paths enforced by backend/internal/library/books.go.
    private static let bookMaskCases: [BookMaskCase] = [
        BookMaskCase(
            name: "progress and status update",
            mutation: UpdateBookMutation(id: "01950000-0000-7000-8000-000000000001", currentPage: 120, status: .reading),
            expectedPaths: ["current_page", "status"]
        ),
        BookMaskCase(
            name: "clearing nullable year and cover while replacing skills",
            mutation: UpdateBookMutation(
                id: "01950000-0000-7000-8000-000000000001",
                publishedYear: .clear,
                customCoverGCSKey: .clear,
                skills: ["Leadership"]
            ),
            expectedPaths: ["published_year", "custom_cover_gcs_key", "skills"]
        ),
    ]

    // Mirrors snake_case paths enforced by backend/internal/library/reflections.go.
    private static let actionMaskCases: [ActionMaskCase] = [
        ActionMaskCase(
            name: "toggling completion only sends is_completed",
            mutation: UpdateActionMutation(id: "01950000-0000-7000-8000-000000000002", isCompleted: true),
            expectedPaths: ["is_completed"]
        ),
        ActionMaskCase(
            name: "editing action text automatically includes is_user_edited",
            mutation: UpdateActionMutation(id: "01950000-0000-7000-8000-000000000002", text: "Practice weekly retro"),
            expectedPaths: ["text", "is_user_edited"]
        ),
    ]

    // Mirrors snake_case paths enforced by backend/internal/me/service.go.
    private static let meMaskCases: [MeMaskCase] = [
        MeMaskCase(
            name: "clearing bio and updating focus skills",
            mutation: UpdateMeMutation(displayName: "Olga", bio: .clear, focusSkills: ["Leadership", "Habits"]),
            expectedPaths: ["display_name", "bio", "focus_skills"]
        ),
        MeMaskCase(
            name: "setting avatar gcs key",
            mutation: UpdateMeMutation(avatarGCSKey: .set("users/u1/avatars/a1.jpg")),
            expectedPaths: ["avatar_gcs_key"]
        ),
    ]

    @Test(arguments: errorCases)
    func mapsGRPCErrorToAPIError(_ testCase: APIErrorCase) {
        let rpcError = RPCError(code: testCase.code, message: testCase.message)
        #expect(GRPCErrorMapper.mapAPIError(rpcError) == testCase.expected)
    }

    @Test(arguments: bookMaskCases)
    func buildsBookUpdateFieldMaskPaths(_ testCase: BookMaskCase) {
        #expect(testCase.mutation.updateMaskPaths == testCase.expectedPaths)
    }

    @Test(arguments: actionMaskCases)
    func buildsActionUpdateFieldMaskPaths(_ testCase: ActionMaskCase) {
        #expect(testCase.mutation.updateMaskPaths == testCase.expectedPaths)
    }

    struct PeriodCase: Sendable, CustomTestStringConvertible {
        let name: String
        let period: InsightsPeriodValue

        var testDescription: String { name }
    }

    private static let periodCases: [PeriodCase] = [
        PeriodCase(name: "three months period", period: .threeMonths),
        PeriodCase(name: "year period", period: .year),
        PeriodCase(name: "all time period", period: .all),
    ]

    @Test(arguments: meMaskCases)
    func buildsMeUpdateFieldMaskPaths(_ testCase: MeMaskCase) {
        #expect(testCase.mutation.updateMaskPaths == testCase.expectedPaths)
    }

    @Test(arguments: periodCases)
    func mapsInsightsPeriodRoundTrip(_ testCase: PeriodCase) {
        let proto = SyncProtoMapper.toProtoInsightsPeriod(testCase.period)
        #expect(SyncProtoMapper.mapInsightsPeriod(proto) == testCase.period)
    }
}
