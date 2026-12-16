import Foundation
import Testing
@testable import ReflectionReadCore

@Suite("Ask My Notes Thread Title and Legacy ID")
struct AskMyNotesThreadTitleTests {
    struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String
        let expected: Result<String, AskMyNotesThreadTitle.ValidationError>

        var testDescription: String { name }
    }

    @Test(arguments: [
        ValidationCase(
            name: "trims surrounding whitespace and collapses internal newlines",
            raw: "  Boundaries\n\t at   work  ",
            expected: .success("Boundaries at work")
        ),
        ValidationCase(
            name: "accepts exact max length boundary",
            raw: String(repeating: "a", count: AskMyNotesThreadTitle.maxLength),
            expected: .success(String(repeating: "a", count: AskMyNotesThreadTitle.maxLength))
        ),
        ValidationCase(
            name: "accepts multi-scalar emoji within unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 11),
            expected: .success(String(repeating: "👨‍👩‍👧‍👦", count: 11))
        ),
        ValidationCase(
            name: "rejects multi-scalar emoji exceeding unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 12),
            expected: .failure(.tooLong(max: AskMyNotesThreadTitle.maxLength))
        ),
        ValidationCase(
            name: "rejects empty or whitespace-only title",
            raw: " \n\t ",
            expected: .failure(.empty)
        ),
        ValidationCase(
            name: "rejects title exceeding max length",
            raw: String(repeating: "a", count: AskMyNotesThreadTitle.maxLength + 1),
            expected: .failure(.tooLong(max: AskMyNotesThreadTitle.maxLength))
        ),
    ])
    func `Validates thread title`(_ testCase: ValidationCase) {
        #expect(AskMyNotesThreadTitle.validate(testCase.raw) == testCase.expected)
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
        DefaultTitleCase(
            name: "clips multi-scalar emoji without splitting grapheme clusters",
            question: String(repeating: "👨‍👩‍👧‍👦", count: 15),
            expected: String(repeating: "👨‍👩‍👧‍👦", count: 11) + "..."
        ),
    ])
    func `Derives default thread title`(_ testCase: DefaultTitleCase) {
        let actual = AskMyNotesThreadTitle.defaultTitle(from: testCase.question)
        #expect(actual == testCase.expected)
        #expect(actual.unicodeScalars.count <= AskMyNotesThreadTitle.maxLength)
    }

    @Test
    func `Derives deterministic valid UUIDv5 for legacy chat adoption`() {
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
