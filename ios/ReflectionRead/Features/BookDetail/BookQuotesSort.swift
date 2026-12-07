import Foundation
import ReflectionReadCore

enum BookQuotesSort: String, CaseIterable, Identifiable, Sendable {
    case newest
    case oldest
    case location

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .newest: "Sort: Newest"
        case .oldest: "Sort: Oldest"
        case .location: "Sort: Page / location"
        }
    }

    var shortTitle: String {
        switch self {
        case .newest: "Newest"
        case .oldest: "Oldest"
        case .location: "Page"
        }
    }

    func sort(_ quotes: [LocalQuote]) -> [LocalQuote] {
        quotes.sorted { lhs, rhs in
            switch self {
            case .newest:
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id > rhs.id

            case .oldest:
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id < rhs.id

            case .location:
                let lhsLocation = QuoteFormValidator.formatDisplayLocation(lhs.location)
                let rhsLocation = QuoteFormValidator.formatDisplayLocation(rhs.location)
                switch (lhsLocation, rhsLocation) {
                case let (left?, right?):
                    let comparison = left.localizedStandardCompare(right)
                    if comparison != .orderedSame {
                        return comparison == .orderedAscending
                    }
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    break
                }
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id > rhs.id
            }
        }
    }
}
