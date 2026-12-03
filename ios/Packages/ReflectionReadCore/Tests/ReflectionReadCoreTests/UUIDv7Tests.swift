import Foundation
import ReflectionReadCore
import Testing

struct UUIDv7Tests {
    struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expectedValid: Bool

        var testDescription: String { name }
    }

    // Derived directly from RFC 9562 Section 5.7 and backend/internal/library/service.go parseUUIDv7.
    private static let validationCases: [ValidationCase] = [
        ValidationCase(
            name: "valid lowercase UUIDv7 with variant 8",
            input: "01950000-0000-7000-8000-000000000001",
            expectedValid: true
        ),
        ValidationCase(
            name: "valid lowercase UUIDv7 with variant b",
            input: "0195a1b2-c3d4-7ef0-b123-456789abcdef",
            expectedValid: true
        ),
        ValidationCase(
            name: "uppercase UUIDv7 rejected by backend exact lowercase check",
            input: "01950000-0000-7000-8000-00000000000A",
            expectedValid: false
        ),
        ValidationCase(
            name: "UUIDv4 rejected",
            input: "550e8400-e29b-41d4-a716-446655440000",
            expectedValid: false
        ),
        ValidationCase(
            name: "nil UUID rejected",
            input: "00000000-0000-0000-0000-000000000000",
            expectedValid: false
        ),
        ValidationCase(
            name: "invalid RFC 9562 variant nibble 0 rejected",
            input: "01950000-0000-7000-0000-000000000001",
            expectedValid: false
        ),
        ValidationCase(
            name: "invalid RFC 9562 variant nibble c rejected",
            input: "01950000-0000-7000-c000-000000000001",
            expectedValid: false
        ),
        ValidationCase(
            name: "non-hyphenated string rejected",
            input: "01950000000070008000000000000001",
            expectedValid: false
        ),
    ]

    @Test(arguments: validationCases)
    func validatesRFC9562LowercaseFormat(_ testCase: ValidationCase) {
        #expect(UUIDv7.isValid(testCase.input) == testCase.expectedValid)
    }

    @Test
    func generatesStrictlyMonotonicLowercaseUUIDv7sWithinSameMillisecond() {
        let fixedTimestamp = Date(timeIntervalSince1970: 1_800_000_000.123)
        let generated = (0..<20).map { _ in UUIDv7.generate(now: fixedTimestamp) }

        for id in generated {
            #expect(UUIDv7.isValid(id) == true)
            #expect(id == id.lowercased())
            #expect(id.count == 36)
        }

        let sorted = generated.sorted()
        #expect(generated == sorted)
        #expect(Set(generated).count == generated.count)
    }
}
