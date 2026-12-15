import Foundation
import GRPCCore
import ReflectionReadCore
import ReflectionReadProto
import Testing

struct WireContractTests {
    struct APIErrorCase: Sendable, CustomTestStringConvertible {
        let name: String
        let code: RPCError.Code
        let message: String
        let expected: APIError

        var testDescription: String { name }
    }

    struct PeriodCase: Sendable, CustomTestStringConvertible {
        let name: String
        let period: InsightsPeriodValue
        let expectedProto: Reflectionread_V1_InsightsPeriod

        var testDescription: String { name }
    }

    private static let errorCases: [APIErrorCase] = [
        APIErrorCase(
            name: "unauthenticated", code: .unauthenticated, message: "auth required", expected: .unauthenticated),
        APIErrorCase(
            name: "permission denied pro_required",
            code: .permissionDenied,
            message: "pro_required",
            expected: .proRequired("Reflection Read Pro is required for end-to-end encrypted cloud sync.")
        ),
        APIErrorCase(
            name: "permission denied generic does not map to proRequired",
            code: .permissionDenied,
            message: "forbidden",
            expected: .failedPrecondition("forbidden")
        ),
        APIErrorCase(
            name: "consent required", code: .failedPrecondition, message: "consent_required", expected: .consentRequired
        ),
        APIErrorCase(
            name: "invalid argument", code: .invalidArgument, message: "bad uuid",
            expected: .invalidArgument("bad uuid")),
        APIErrorCase(
            name: "not found", code: .notFound, message: "blob not found", expected: .notFound("blob not found")),
        APIErrorCase(
            name: "already exists", code: .alreadyExists, message: "conflict", expected: .alreadyExists("conflict")),
        APIErrorCase(
            name: "resource exhausted quota", code: .resourceExhausted, message: "quota reached",
            expected: .resourceExhausted("quota reached")),
        APIErrorCase(name: "cancelled", code: .cancelled, message: "cancelled", expected: .cancelled),
        APIErrorCase(
            name: "unavailable", code: .unavailable, message: "daily cap", expected: .unavailable("daily cap")),
    ]

    private static let periodCases: [PeriodCase] = [
        PeriodCase(name: "three months period", period: .threeMonths, expectedProto: .threeMonths),
        PeriodCase(name: "year period", period: .year, expectedProto: .year),
        PeriodCase(name: "all time period", period: .all, expectedProto: .all),
        PeriodCase(name: "unspecified period", period: .unspecified, expectedProto: .unspecified),
    ]

    @Test(arguments: errorCases)
    func mapsGRPCErrorToAPIError(_ testCase: APIErrorCase) {
        let rpcError = RPCError(code: testCase.code, message: testCase.message)
        #expect(GRPCErrorMapper.mapAPIError(rpcError) == testCase.expected)
    }

    @Test(arguments: periodCases)
    func mapsInsightsPeriodToProto(_ testCase: PeriodCase) {
        #expect(SyncProtoMapper.toProtoInsightsPeriod(testCase.period) == testCase.expectedProto)
    }

    @Test
    func editingActionTextAutomaticallyMarksActionAsUserEdited() {
        let toggleOnly = UpdateActionMutation(id: "01950000-0000-7000-8000-000000000002", isCompleted: true)
        #expect(toggleOnly.isUserEdited == nil)

        let textEdit = UpdateActionMutation(id: "01950000-0000-7000-8000-000000000002", text: "Practice weekly retro")
        #expect(textEdit.isUserEdited == true)
    }

    @Test
    func mapsPushRecordItemToProtoPreservingVersionsAndDeleteFlag() {
        let ciphertext = Data([0x01, 0x02, 0x03])
        let dto = PushRecordItemDTO(
            recordID: "01950000-0000-7000-8000-000000000003",
            expectedVersion: 4,
            version: 5,
            ciphertext: ciphertext,
            deleted: true
        )

        let proto = SyncProtoMapper.toProtoPushRecordItem(dto)
        #expect(proto.recordID == dto.recordID)
        #expect(proto.expectedVersion == 4)
        #expect(proto.version == 5)
        #expect(proto.ciphertext == ciphertext)
        #expect(proto.deleted == true)
    }
}
