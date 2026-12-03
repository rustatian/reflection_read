public struct BillingSyncResult: Sendable, Equatable {
    public let entitlement: EntitlementInfo
    public let quota: QuotaInfo

    public init(entitlement: EntitlementInfo, quota: QuotaInfo) {
        self.entitlement = entitlement
        self.quota = quota
    }
}
