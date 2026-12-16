import Foundation
import Testing
@testable import ReflectionReadCore

@Suite("Ask My Notes Thread Title and Legacy ID")
struct AskMyNotesThreadTitleTests {
    struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String
        let expectedTitle: String?
        let expectedError: AskMyNotesThreadTitle.ValidationError?

        var testDescription: String { name }
    }

    @Test(arguments: [
        ValidationCase(
            name: "trims surrounding whitespace and collapses internal newlines",
            raw: "  Boundaries\n\t at   work  ",
            expectedTitle: "Boundaries at work",
            expectedError: nil
        ),
        ValidationCase(
            name: "accepts exact max length boundary",
            raw: String(repeating: "a", count: AskMyNotesThreadTitle.maxLength),
            expectedTitle: String(repeating: "a", count: AskMyNotesThreadTitle.maxLength),
            expectedError: nil
        ),
        ValidationCase(
            name: "accepts multi-scalar emoji within unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 11),
            expectedTitle: String(repeating: "👨‍👩‍👧‍👦", count: 11),
            expectedError: nil
        ),
        ValidationCase(
            name: "rejects multi-scalar emoji exceeding unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 12),
            expectedTitle: nil,
            expectedError: .tooLong(max: AskMyNotesThreadTitle.maxLength)
        ),
        ValidationCase(
            name: "rejects empty or whitespace-only title",
            raw: " \n\t ",
            expectedTitle: nil,
            expectedError: .empty
        ),
        ValidationCase(
            name: "rejects title exceeding max length",
            raw: String(repeating: "a", count: AskMyNotesThreadTitle.maxLength + 1),
            expectedTitle: nil,
            expectedError: .tooLong(max: AskMyNotesThreadTitle.maxLength)
        ),
    ])
    func validatesThreadTitle(_ testCase: ValidationCase) {
        let result = AskMyNotesThreadTitle.validate(testCase.raw)
        switch (result, testCase.expectedError) {
        case let (.success(clean), nil):
            #expect(clean == testCase.expectedTitle)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected validation outcome for \(testCase.name): \(result)")
        }
    }

    struct DefaultTitleCase: Sendable, CustomTestStringConvertible {
        let name: String
        let question: String
        let expected: String

        var testDescription: String { name }
    }

    @Test(arguments: [
        DefaultTitleCase(
            name: "falls back to New chat for whitespace-only input",
            question: " \n\t ",
            expected: AskMyNotesThreadTitle.fallbackTitle
        ),
        DefaultTitleCase(
            name: "collapses newlines and keeps short questions intact",
            question: "What did I say\nabout boundaries?",
            expected: "What did I say about boundaries?"
        ),
        DefaultTitleCase(
            name: "clips long sentence at word boundary with ellipsis",
            question:
                "How did Adam Grant describe strategic givers versus matchers when managing difficult teammates at work?",
            expected: "How did Adam Grant describe strategic givers versus matchers when managing..."
        ),
        DefaultTitleCase(
            name: "clips unbroken long token within max length",
            question: String(repeating: "x", count: 95),
            expected: String(repeating: "x", count: AskMyNotesThreadTitle.maxLength - 3) + "..."
        ),
    ])
    func derivesDefaultTitle(_ testCase: DefaultTitleCase) {
        let actual = AskMyNotesThreadTitle.defaultTitle(from: testCase.question)
        #expect(actual == testCase.expected)
        #expect(actual.unicodeScalars.count <= AskMyNotesThreadTitle.maxLength)
    }

    @Test
    func clipsEmojiQuestionWithoutSplittingGraphemeClustersOrExceedingBudget() {
        let familyEmoji = "👨‍👩‍👧‍👦"
        let question = String(repeating: familyEmoji, count: 15)
        let actual = AskMyNotesThreadTitle.defaultTitle(from: question)

        #expect(actual == String(repeating: familyEmoji, count: 11) + "...")
        #expect(actual.unicodeScalars.count == AskMyNotesThreadTitle.maxLength)
    }

    @Test
    func derivesDeterministicValidNonNilUUIDForLegacyBookAdoption() {
        let bookA = "01950000-0000-7000-8000-000000000101"
        let bookB = "01950000-0000-7000-8000-000000000102"

        let idA1 = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookA)
        let idA2 = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookA)
        let idB = AskMyNotesThreadTitle.deterministicLegacyThreadID(forBookID: bookB)

        #expect(idA1 == idA2)
        #expect(idA1 != idB)
        #expect(UUID(uuidString: idA1) != nil)
        #expect(idA1 == idA1.lowercased())
        #expect(idA1 != "00000000-0000-0000-0000-000000000000")

        let chars = Array(idA1)
        #expect(chars[14] == "5")
        #expect(["8", "9", "a", "b"].contains(chars[19]))
    }
}
