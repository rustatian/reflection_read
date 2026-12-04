import Foundation

struct SubscriptionComparisonRow: Sendable, Identifiable, Equatable {
    let id: String
    let feature: String
    let freeValue: String
    let proValue: String
}

enum SubscriptionProductCatalog {
    static let monthlyProductID = "com.rustatian.reflectionread.pro.monthly"
    static let annualProductID = "com.rustatian.reflectionread.pro.annual"
    static let defaultEntitlementLookupKey = "reflection_read_pro"
    static let allProductIDs = [annualProductID, monthlyProductID]

    static func missingProductIDs(from loadedProductIDs: Set<String>) -> [String] {
        allProductIDs.filter { !loadedProductIDs.contains($0) }
    }

    // Mirrors Free and Pro tier limits in backend/internal/auth/service.go.
    static let comparisonRows: [SubscriptionComparisonRow] = [
        SubscriptionComparisonRow(
            id: "books",
            feature: "Books & text notes",
            freeValue: "Unlimited",
            proValue: "Unlimited"
        ),
        SubscriptionComparisonRow(
            id: "voice",
            feature: "Voice transcription",
            freeValue: "10 min / mo",
            proValue: "300 min / mo"
        ),
        SubscriptionComparisonRow(
            id: "reflections",
            feature: "AI book reflections",
            freeValue: "2 / mo",
            proValue: "150 / mo"
        ),
        SubscriptionComparisonRow(
            id: "insights",
            feature: "Reading insights & timeline",
            freeValue: "Included",
            proValue: "Included"
        ),
    ]

    static func period(for productID: String) -> SubscriptionPlanPeriod {
        if productID == annualProductID || productID.localizedCaseInsensitiveContains("annual") || productID.localizedCaseInsensitiveContains("yearly") {
            return .annual
        }
        return .monthly
    }

    static func annualSavingsPercent(monthlyPrice: Decimal, annualPrice: Decimal) -> Int? {
        let yearlyAtMonthly = monthlyPrice * 12
        guard yearlyAtMonthly > 0, annualPrice > 0, annualPrice < yearlyAtMonthly else {
            return nil
        }
        let savings = ((yearlyAtMonthly - annualPrice) / yearlyAtMonthly) * 100
        let rounded = Int(NSDecimalNumber(decimal: savings).doubleValue.rounded())
        return rounded >= 5 ? rounded : nil
    }

    static func trialDurationText(unit: SubscriptionTrialUnit, value: Int) -> String {
        let clamped = max(1, value)
        switch unit {
        case .day:
            return "\(clamped)-day free trial"
        case .week:
            return "\(clamped * 7)-day free trial"
        case .month:
            return clamped == 1 ? "1-month free trial" : "\(clamped)-month free trial"
        case .year:
            return clamped == 1 ? "1-year free trial" : "\(clamped)-year free trial"
        }
    }

    static func applyAnnualSavingsBadges(to plans: [SubscriptionPlan]) -> [SubscriptionPlan] {
        let monthlyPrice = plans.first(where: { $0.period == .monthly })?.decimalPrice
        let annualPrice = plans.first(where: { $0.period == .annual })?.decimalPrice
        let savingsBadge: String? = if let monthlyPrice, let annualPrice,
            let percent = annualSavingsPercent(monthlyPrice: monthlyPrice, annualPrice: annualPrice)
        {
            "Save \(percent)%"
        } else {
            nil
        }

        return plans
            .map { plan in
                guard plan.period == .annual else { return plan }
                return SubscriptionPlan(
                    productID: plan.productID,
                    period: plan.period,
                    title: plan.title,
                    localizedPrice: plan.localizedPrice,
                    decimalPrice: plan.decimalPrice,
                    introductoryOfferText: plan.introductoryOfferText,
                    savingsBadgeText: savingsBadge ?? plan.savingsBadgeText
                )
            }
            .sorted { lhs, rhs in
                if lhs.period.sortPriority != rhs.period.sortPriority {
                    return lhs.period.sortPriority < rhs.period.sortPriority
                }
                return lhs.productID < rhs.productID
            }
    }
}
