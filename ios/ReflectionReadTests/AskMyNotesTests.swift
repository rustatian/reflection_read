import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct AskMyNotesTests {
    struct QuestionCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String
        let expected: String?
        let expectedError: AskMyNotesValidation.ValidationError?

        var testDescription: String { name }
    }

    @Test(arguments: [
        QuestionCase(
            name: "trims surrounding whitespace on valid question",
            raw: "  What did I say about boundaries? \n",
            expected: "What did I say about boundaries?",
            expectedError: nil
        ),
        QuestionCase(
            name: "accepts exact max question length",
            raw: String(repeating: "q", count: AskMyNotesValidation.maxQuestionLength),
            expected: String(repeating: "q", count: AskMyNotesValidation.maxQuestionLength),
            expectedError: nil
        ),
        QuestionCase(
            name: "rejects whitespace-only question",
            raw: " \n\t ",
            expected: nil,
            expectedError: .emptyQuestion
        ),
        QuestionCase(
            name: "rejects question exceeding max length",
            raw: String(repeating: "q", count: AskMyNotesValidation.maxQuestionLength + 1),
            expected: nil,
            expectedError: .questionTooLong(max: AskMyNotesValidation.maxQuestionLength)
        ),
    ])
    func validatesQuestion(_ testCase: QuestionCase) {
        let result = AskMyNotesValidation.validateQuestion(testCase.raw)
        switch (result, testCase.expectedError) {
        case let (.success(clean), nil):
            #expect(clean == testCase.expected)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected result for \(testCase.name): \(result)")
        }
    }

    struct BudgetSelectionCase: Sendable, CustomTestStringConvertible {
        let name: String
        let contents: [String]
        let maxCount: Int
        let maxTotalCharacters: Int
        let expectedSelectedIndices: [Int]

        var testDescription: String { name }
    }

    @Test(arguments: [
        BudgetSelectionCase(
            name: "drops blank notes and keeps newest within maxCount in chronological order",
            contents: ["Oldest note", "  ", "Middle note", "Newest note"],
            maxCount: 2,
            maxTotalCharacters: 1_000,
            expectedSelectedIndices: [2, 3]
        ),
        BudgetSelectionCase(
            name: "drops older notes exceeding character budget while keeping newest",
            contents: ["1234567890", "abcdefghij", "klmno"],
            maxCount: 10,
            maxTotalCharacters: 15,
            expectedSelectedIndices: [1, 2]
        ),
        BudgetSelectionCase(
            name: "retains chronological ties by deterministic id order",
            contents: ["Alpha", "Beta"],
            maxCount: 2,
            maxTotalCharacters: 100,
            expectedSelectedIndices: [0, 1]
        ),
    ])
    func selectsNotesWithinBudgetPreservingNewestChronological(_ testCase: BudgetSelectionCase) {
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let items = testCase.contents.enumerated().map { index, content in
            AskMyNotesNoteItem(
                id: "note-\(index)",
                kind: .text,
                content: content,
                createdAt: baseDate.addingTimeInterval(Double(index * 60))
            )
        }

        let selected = AskMyNotesValidation.selectNotesWithinBudget(
            items,
            maxCount: testCase.maxCount,
            maxTotalCharacters: testCase.maxTotalCharacters
        )

        #expect(selected.map(\.id) == testCase.expectedSelectedIndices.map { "note-\($0)" })
    }

    @Test
    func clipsSingleOversizedNewestNoteToTotalBudget() {
        let oversized = String(repeating: "x", count: 50)
        let selected = AskMyNotesValidation.selectNotesWithinBudget(
            [AskMyNotesNoteItem(id: "big", kind: .text, content: oversized, createdAt: Date())],
            maxCount: 5,
            maxTotalCharacters: 20
        )

        #expect(selected.count == 1)
        #expect(selected.first?.content.count == 20)
    }

    struct HistoryTrimCase: Sendable, CustomTestStringConvertible {
        let name: String
        let turns: [StatelessChatTurnInput]
        let maxTurns: Int
        let maxTurnChars: Int
        let maxTotalChars: Int
        let expectedContents: [String]

        var testDescription: String { name }
    }

    @Test(arguments: [
        HistoryTrimCase(
            name: "skips blank turns and keeps newest turns up to maxTurns in chronological order",
            turns: [
                StatelessChatTurnInput(role: .user, content: "First"),
                StatelessChatTurnInput(role: .assistant, content: "   "),
                StatelessChatTurnInput(role: .user, content: "Second"),
                StatelessChatTurnInput(role: .assistant, content: "Third"),
            ],
            maxTurns: 2,
            maxTurnChars: 100,
            maxTotalChars: 500,
            expectedContents: ["Second", "Third"]
        ),
        HistoryTrimCase(
            name: "caps individual turn length and total history character budget",
            turns: [
                StatelessChatTurnInput(role: .user, content: "older"),
                StatelessChatTurnInput(role: .assistant, content: "1234567890"),
                StatelessChatTurnInput(role: .user, content: "abcde"),
            ],
            maxTurns: 8,
            maxTurnChars: 6,
            maxTotalChars: 11,
            expectedContents: ["123456", "abcde"]
        ),
    ])
    func normalizesChatHistoryWithinBudget(_ testCase: HistoryTrimCase) {
        let result = AskMyNotesValidation.normalizeHistory(
            testCase.turns,
            maxTurns: testCase.maxTurns,
            maxTurnCharacters: testCase.maxTurnChars,
            maxTotalCharacters: testCase.maxTotalChars
        )
        #expect(result.map(\.content) == testCase.expectedContents)
    }
}
