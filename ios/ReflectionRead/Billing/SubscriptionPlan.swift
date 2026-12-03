import Foundation

enum SubscriptionPlanPeriod: String, Sendable, Equatable {
    case annual
    case monthly

    var displayTitle: String {
        switch self {
        case .annual: "Pro Annual"
        case .monthly: "Pro Monthly"
        }
    }

    var unitSuffix: String {
        switch self {
        case .annual: "year"
        case .monthly: "month"
        }
    }

    var sortPriority: Int {
        switch self {
        case .annual: 0
        case .monthly: 1
        }
    }
}

enum SubscriptionTrialUnit: Sendable, Equatable {
    case day
    case week
    case month
    case year
}

struct SubscriptionPlan: Sendable, Identifiable, Equatable {
    let id: String
    let productID: String
    let period: SubscriptionPlanPeriod
    let title: String
    let localizedPrice: String
    let decimalPrice: Decimal
    let introductoryOfferText: String?
    let savingsBadgeText: String?

    init(
        productID: String,
        period: SubscriptionPlanPeriod,
        title: String,
        localizedPrice: String,
        decimalPrice: Decimal,
        introductoryOfferText: String? = nil,
        savingsBadgeText: String? = nil
    ) {
        self.id = productID
        self.productID = productID
        self.period = period
        self.title = title
        self.localizedPrice = localizedPrice
        self.decimalPrice = decimalPrice
        self.introductoryOfferText = introductoryOfferText
        self.savingsBadgeText = savingsBadgeText
    }

    var renewalSummary: String {
        if let introductoryOfferText {
            return "\(introductoryOfferText), then \(localizedPrice)/\(period.unitSuffix)"
        }
        return "\(localizedPrice)/\(period.unitSuffix)"
    }

    var ctaTitle: String {
        if let introductoryOfferText {
            return "Start \(introductoryOfferText)"
        }
        return "Continue with \(title)"
    }
}
