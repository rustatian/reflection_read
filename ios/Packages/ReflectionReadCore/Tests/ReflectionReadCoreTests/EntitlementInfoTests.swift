import Foundation
import ReflectionReadCore
import Testing

struct EntitlementInfoTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let tier: SubscriptionTier
        let status: EntitlementStatus
        let expiresOffsetSeconds: TimeInterval?
        let expectedActivePro: Bool

        var testDescription: String { name }
    }

    // Mirrors HasActiveProEntitlement in backend/internal/auth/service.go.
    private static let cases: [Case] = [
        Case(
            name: "pro active with future expiry is active pro",
            tier: .pro,
            status: .active,
            expiresOffsetSeconds: 3600,
            expectedActivePro: true
        ),
        Case(
            name: "pro grace period with nil expiry is active pro",
            tier: .pro,
            status: .gracePeriod,
            expiresOffsetSeconds: nil,
            expectedActivePro: true
        ),
        Case(
            name: "pro active with past expiry is not active pro",
            tier: .pro,
            status: .active,
            expiresOffsetSeconds: -1,
            expectedActivePro: false
        ),
        Case(
            name: "pro active expiring at exact now is not active pro",
            tier: .pro,
            status: .active,
            expiresOffsetSeconds: 0,
            expectedActivePro: false
        ),
        Case(
            name: "pro revoked with future expiry is not active pro",
            tier: .pro,
            status: .revoked,
            expiresOffsetSeconds: 3600,
            expectedActivePro: false
        ),
        Case(
            name: "free active is not active pro",
            tier: .free,
            status: .active,
            expiresOffsetSeconds: nil,
            expectedActivePro: false
        ),
    ]

    @Test(arguments: cases)
    func evaluatesActivePro(_ testCase: Case) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiresAt = testCase.expiresOffsetSeconds.map { now.addingTimeInterval($0) }
        let entitlement = EntitlementInfo(
            tier: testCase.tier,
            status: testCase.status,
            expiresAt: expiresAt,
            willRenew: true,
            updatedAt: now
        )
        #expect(entitlement.isActivePro(at: now) == testCase.expectedActivePro)
    }
}
