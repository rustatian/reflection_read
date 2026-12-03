import ReflectionReadCore
import SwiftUI

enum InsightsPeriodSelection: String, CaseIterable, Identifiable, Sendable {
    case threeMonths
    case year
    case allTime

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .threeMonths: "3 months"
        case .year: "Year"
        case .allTime: "All time"
        }
    }

    var apiPeriod: InsightsPeriodValue {
        switch self {
        case .threeMonths: .threeMonths
        case .year: .year
        case .allTime: .all
        }
    }
}
