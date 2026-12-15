import Foundation
import Testing
@testable import ReflectionRead

struct BookFormValidationTests {
    private struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let title: String
        let author: String
        let yearText: String
        let pagesText: String
        let skills: [String]
        let expectedError: BookFormValidationError?
        let expectedTitle: String?
        let expectedAuthor: String?
        let expectedYear: Int?
        let expectedPages: Int?
        let expectedSkills: [String]?

        var testDescription: String { name }
    }

    private struct ISBNCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String
        let expected: String?

        var testDescription: String { name }
    }

    private static let validationCases: [ValidationCase] = [
        ValidationCase(
            name: "valid complete book trims whitespace and deduplicates skills case-insensitively",
            title: "  Give and Take  ",
            author: "  Adam Grant  ",
            yearText: " 2013 ",
            pagesText: " 320 ",
            skills: ["Leadership", " leadership ", "Collaboration"],
            expectedError: nil,
            expectedTitle: "Give and Take",
            expectedAuthor: "Adam Grant",
            expectedYear: 2013,
            expectedPages: 320,
            expectedSkills: ["Leadership", "Collaboration"]
        ),
        ValidationCase(
            name: "valid manual book allows empty year and pages",
            title: "Custom Notes Book",
            author: "Jane Doe",
            yearText: "  ",
            pagesText: "",
            skills: [],
            expectedError: nil,
            expectedTitle: "Custom Notes Book",
            expectedAuthor: "Jane Doe",
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: []
        ),
        ValidationCase(
            name: "rejects blank title",
            title: "   ",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "320",
            skills: [],
            expectedError: .emptyTitle,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects title longer than 300 characters",
            title: String(repeating: "a", count: 301),
            author: "Adam Grant",
            yearText: "",
            pagesText: "",
            skills: [],
            expectedError: .titleTooLong,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects blank author",
            title: "Give and Take",
            author: "\n\t ",
            yearText: "2013",
            pagesText: "320",
            skills: [],
            expectedError: .emptyAuthor,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects author longer than 200 characters",
            title: "Give and Take",
            author: String(repeating: "b", count: 201),
            yearText: "",
            pagesText: "",
            skills: [],
            expectedError: .authorTooLong,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects published year below 1000",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "999",
            pagesText: "320",
            skills: [],
            expectedError: .invalidYear,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects published year above 2100",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2101",
            pagesText: "320",
            skills: [],
            expectedError: .invalidYear,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects non-numeric year",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "twenty",
            pagesText: "320",
            skills: [],
            expectedError: .invalidYear,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects zero page count",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "0",
            skills: [],
            expectedError: .invalidPageCount,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects negative page count",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "-12",
            skills: [],
            expectedError: .invalidPageCount,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects page count exceeding Int32 max",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "2147483648",
            skills: [],
            expectedError: .invalidPageCount,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects more than 15 distinct skills",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "320",
            skills: (1...16).map { "Skill \($0)" },
            expectedError: .tooManySkills,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "accepts exact inclusive lower and maximum field limits",
            title: String(repeating: "a", count: BookFormValidator.maxTitleLength),
            author: String(repeating: "b", count: BookFormValidator.maxAuthorLength),
            yearText: "1000",
            pagesText: "1",
            skills: (1...14).map { "Skill \($0)" } + [String(repeating: "s", count: BookFormValidator.maxSkillLength)],
            expectedError: nil,
            expectedTitle: String(repeating: "a", count: BookFormValidator.maxTitleLength),
            expectedAuthor: String(repeating: "b", count: BookFormValidator.maxAuthorLength),
            expectedYear: 1000,
            expectedPages: 1,
            expectedSkills: (1...14).map { "Skill \($0)" } + [
                String(repeating: "s", count: BookFormValidator.maxSkillLength)
            ]
        ),
        ValidationCase(
            name: "accepts exact inclusive upper year and Int32 max page count",
            title: "Upper Bound Book",
            author: "Upper Bound Author",
            yearText: "2100",
            pagesText: "2147483647",
            skills: [],
            expectedError: nil,
            expectedTitle: "Upper Bound Book",
            expectedAuthor: "Upper Bound Author",
            expectedYear: 2100,
            expectedPages: Int(Int32.max),
            expectedSkills: []
        ),
        ValidationCase(
            name: "rejects blank skill inside skills array",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "320",
            skills: ["Leadership", "   "],
            expectedError: .emptySkill,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
        ValidationCase(
            name: "rejects skill name longer than 60 characters",
            title: "Give and Take",
            author: "Adam Grant",
            yearText: "2013",
            pagesText: "320",
            skills: [String(repeating: "s", count: 61)],
            expectedError: .skillTooLong,
            expectedTitle: nil,
            expectedAuthor: nil,
            expectedYear: nil,
            expectedPages: nil,
            expectedSkills: nil
        ),
    ]

    private static let isbnCases: [ISBNCase] = [
        ISBNCase(name: "accepts hyphenated 978 ISBN-13", raw: "978-0-14-312498-6", expected: "9780143124986"),
        ISBNCase(name: "accepts 979 ISBN-13 with spaces", raw: "979 8 1234 5678 9", expected: "9798123456789"),
        ISBNCase(name: "accepts ISBN-10 ending in lowercase x", raw: "0-8044-2957-x", expected: "080442957X"),
        ISBNCase(name: "rejects non-book EAN-13 prefix", raw: "5012345678900", expected: nil),
        ISBNCase(name: "rejects short barcode", raw: "12345678", expected: nil),
        ISBNCase(
            name: "rejects title text containing embedded 13 digits", raw: "Edition 9780143124986 revised",
            expected: nil),
    ]

    private struct AppendSkillCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let existing: [String]
        let expectedError: BookFormValidationError?
        let expectedResult: [String]?

        var testDescription: String { name }
    }

    private static let appendSkillCases: [AppendSkillCase] = [
        AppendSkillCase(
            name: "appends trimmed skill",
            input: "  Focus  ",
            existing: ["Leadership"],
            expectedError: nil,
            expectedResult: ["Leadership", "Focus"]
        ),
        AppendSkillCase(
            name: "ignores case-insensitive duplicate skill",
            input: "leadership",
            existing: ["Leadership"],
            expectedError: nil,
            expectedResult: ["Leadership"]
        ),
        AppendSkillCase(
            name: "rejects empty skill",
            input: "   ",
            existing: [],
            expectedError: .emptySkill,
            expectedResult: nil
        ),
        AppendSkillCase(
            name: "rejects skill over 60 characters",
            input: String(repeating: "x", count: 61),
            existing: [],
            expectedError: .skillTooLong,
            expectedResult: nil
        ),
        AppendSkillCase(
            name: "rejects appending 16th skill",
            input: "Sixteenth",
            existing: (1...15).map { "Skill \($0)" },
            expectedError: .tooManySkills,
            expectedResult: nil
        ),
    ]

    @Test(arguments: validationCases)
    private func validatesBookFormAgainstBackendRules(_ testCase: ValidationCase) {
        let result = BookFormValidator.validate(
            title: testCase.title,
            author: testCase.author,
            yearText: testCase.yearText,
            pagesText: testCase.pagesText,
            skills: testCase.skills
        )

        switch (result, testCase.expectedError) {
        case let (.success(validated), nil):
            #expect(validated.title == testCase.expectedTitle)
            #expect(validated.author == testCase.expectedAuthor)
            #expect(validated.publishedYear == testCase.expectedYear)
            #expect(validated.pageCount == testCase.expectedPages)
            #expect(validated.skills == testCase.expectedSkills)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected validation outcome for \(testCase.name): \(result)")
        }
    }

    @Test(arguments: isbnCases)
    private func normalizesScannedBarcodesToValidISBN(_ testCase: ISBNCase) {
        #expect(BookFormValidator.normalizedISBN(from: testCase.raw) == testCase.expected)
    }

    private struct SanitizeSuggestedSkillsCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: [String]
        let expected: [String]

        var testDescription: String { name }
    }

    private static let sanitizeSuggestedSkillsCases: [SanitizeSuggestedSkillsCase] = [
        SanitizeSuggestedSkillsCase(
            name: "trims blanks deduplicates case-insensitively and drops oversized items",
            input: ["  Focus ", "", "   ", "focus", String(repeating: "x", count: 61), "Systems"],
            expected: ["Focus", "Systems"]
        ),
        SanitizeSuggestedSkillsCase(
            name: "caps sanitized suggestions at 15 distinct items",
            input: (1...20).map { "Skill \($0)" },
            expected: (1...15).map { "Skill \($0)" }
        ),
    ]

    @Test(arguments: appendSkillCases)
    private func appendsSkillsWithDeduplicationAndLimits(_ testCase: AppendSkillCase) {
        let result = BookFormValidator.appendSkill(testCase.input, to: testCase.existing)
        switch (result, testCase.expectedError) {
        case let (.success(skills), nil):
            #expect(skills == testCase.expectedResult)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected appendSkill outcome for \(testCase.name): \(result)")
        }
    }

    @Test(arguments: sanitizeSuggestedSkillsCases)
    private func sanitizesSuggestedSkillsAgainstLimits(_ testCase: SanitizeSuggestedSkillsCase) {
        #expect(BookFormValidator.sanitizeSuggestedSkills(testCase.input) == testCase.expected)
    }
}
