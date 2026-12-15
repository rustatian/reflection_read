import Foundation

enum BookFormValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyTitle
    case titleTooLong
    case emptyAuthor
    case authorTooLong
    case invalidYear
    case invalidPageCount
    case tooManySkills
    case emptySkill
    case skillTooLong

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            "Enter a book title."
        case .titleTooLong:
            "Book title must be 300 characters or fewer."
        case .emptyAuthor:
            "Enter an author name."
        case .authorTooLong:
            "Author name must be 200 characters or fewer."
        case .invalidYear:
            "Year must be between 1000 and 2100."
        case .invalidPageCount:
            "Pages must be a positive number."
        case .tooManySkills:
            "You can add up to 15 skills per book."
        case .emptySkill:
            "Enter a skill name."
        case .skillTooLong:
            "Each skill must be 60 characters or fewer."
        }
    }
}

struct ValidatedBookForm: Sendable, Equatable {
    let title: String
    let author: String
    let publishedYear: Int?
    let pageCount: Int?
    let skills: [String]
}

enum BookFormValidator {
    static let maxTitleLength = 300
    static let maxAuthorLength = 200
    static let minPublishedYear = 1000
    static let maxPublishedYear = 2100
    static let maxSkills = 15
    static let maxSkillLength = 60

    static func validate(
        title: String,
        author: String,
        yearText: String,
        pagesText: String,
        skills: [String]
    ) -> Result<ValidatedBookForm, BookFormValidationError> {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty {
            return .failure(.emptyTitle)
        }
        if trimmedTitle.count > maxTitleLength {
            return .failure(.titleTooLong)
        }

        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAuthor.isEmpty {
            return .failure(.emptyAuthor)
        }
        if trimmedAuthor.count > maxAuthorLength {
            return .failure(.authorTooLong)
        }

        let publishedYear: Int?
        let trimmedYear = yearText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedYear.isEmpty {
            publishedYear = nil
        } else if let parsedYear = Int(trimmedYear), (minPublishedYear...maxPublishedYear).contains(parsedYear) {
            publishedYear = parsedYear
        } else {
            return .failure(.invalidYear)
        }

        let pageCount: Int?
        let trimmedPages = pagesText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPages.isEmpty {
            pageCount = nil
        } else if let parsedPages = Int(trimmedPages), (1...Int(Int32.max)).contains(parsedPages) {
            pageCount = parsedPages
        } else {
            return .failure(.invalidPageCount)
        }

        let normalizedSkills: [String]
        switch normalizeSkills(skills) {
        case let .success(validSkills):
            normalizedSkills = validSkills
        case let .failure(error):
            return .failure(error)
        }

        return .success(
            ValidatedBookForm(
                title: trimmedTitle,
                author: trimmedAuthor,
                publishedYear: publishedYear,
                pageCount: pageCount,
                skills: normalizedSkills
            )
        )
    }

    static func normalizeSkills(_ rawSkills: [String]) -> Result<[String], BookFormValidationError> {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(rawSkills.count, maxSkills))

        for raw in rawSkills {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return .failure(.emptySkill)
            }
            if trimmed.count > maxSkillLength {
                return .failure(.skillTooLong)
            }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }

        if result.count > maxSkills {
            return .failure(.tooManySkills)
        }
        return .success(result)
    }

    static func appendSkill(_ rawSkill: String, to existing: [String]) -> Result<[String], BookFormValidationError> {
        let trimmed = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.emptySkill)
        }
        if trimmed.count > maxSkillLength {
            return .failure(.skillTooLong)
        }
        let lower = trimmed.lowercased()
        if existing.contains(where: { $0.lowercased() == lower }) {
            return .success(existing)
        }
        if existing.count >= maxSkills {
            return .failure(.tooManySkills)
        }
        return .success(existing + [trimmed])
    }

    static func sanitizeSuggestedSkills(_ rawSkills: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(rawSkills.count, maxSkills))

        for raw in rawSkills {
            guard result.count < maxSkills else { break }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maxSkillLength else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    nonisolated static func normalizedISBN(from raw: String) -> String? {
        let stripped =
            raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace && $0 != "-" }
            .uppercased()

        let isASCIIDigit: (Character) -> Bool = { char in
            guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else { return false }
            return scalar.value >= 0x30 && scalar.value <= 0x39
        }

        if stripped.count == 13, stripped.hasPrefix("978") || stripped.hasPrefix("979"),
            stripped.allSatisfy(isASCIIDigit)
        {
            return stripped
        }
        if stripped.count == 10 {
            let prefix = stripped.dropLast()
            guard prefix.allSatisfy(isASCIIDigit), let last = stripped.last, isASCIIDigit(last) || last == "X" else {
                return nil
            }
            return stripped
        }
        return nil
    }
}
