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
                let lhsLocation = QuoteFormValidator.normalizedOptionalField(lhs.location)
                let rhsLocation = QuoteFormValidator.normalizedOptionalField(rhs.location)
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

struct ValidatedQuoteInput: Sendable, Equatable {
    let text: String
    let location: String?
    let note: String?
}

enum QuoteFormValidator {
    static let maxQuoteTextLength = 4_000
    static let maxLocationLength = 80
    static let maxPersonalNoteLength = 4_000

    enum ValidationError: LocalizedError, Equatable {
        case emptyText
        case textTooLong(max: Int)
        case locationTooLong(max: Int)
        case noteTooLong(max: Int)

        var errorDescription: String? {
            switch self {
            case .emptyText:
                "Enter the quote text before saving."
            case let .textTooLong(max):
                "Keep quote text within \(max) characters."
            case let .locationTooLong(max):
                "Keep page or location within \(max) characters."
            case let .noteTooLong(max):
                "Keep your personal note within \(max) characters."
            }
        }
    }

    static func validate(
        text: String,
        location: String,
        note: String
    ) -> Result<ValidatedQuoteInput, ValidationError> {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            return .failure(.emptyText)
        }
        guard trimmedText.count <= maxQuoteTextLength else {
            return .failure(.textTooLong(max: maxQuoteTextLength))
        }

        let cleanLocation = normalizedOptionalField(location)
        if let cleanLocation, cleanLocation.count > maxLocationLength {
            return .failure(.locationTooLong(max: maxLocationLength))
        }

        let cleanNote = normalizedOptionalField(note)
        if let cleanNote, cleanNote.count > maxPersonalNoteLength {
            return .failure(.noteTooLong(max: maxPersonalNoteLength))
        }

        return .success(ValidatedQuoteInput(text: trimmedText, location: cleanLocation, note: cleanNote))
    }

    static func normalizedOptionalField(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func formatDisplayQuote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let openingQuotes: Set<Character> = ["\"", "“", "‘", "«", "„"]
        let closingQuotes: Set<Character> = ["\"", "”", "’", "»"]
        if let first = trimmed.first, let last = trimmed.last,
           openingQuotes.contains(first), closingQuotes.contains(last), trimmed.count >= 2 {
            return trimmed
        }
        return "“\(trimmed)”"
    }

    static func formatDisplayLocation(_ raw: String?) -> String? {
        guard let trimmed = normalizedOptionalField(raw) else {
            return nil
        }
        let allDigits = trimmed.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains)
        if allDigits {
            return "p. \(trimmed)"
        }
        return trimmed
    }
}
