import Foundation
import Testing
@testable import ReflectionReadCore

struct ReflectQuestionNoteBudgetTests {
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private struct BudgetCase: Sendable, CustomTestStringConvertible {
        let name: String
        let notes: [StatelessBookNoteInput]
        let maxCount: Int
        let maxTotalScalars: Int
        let expectedIDs: [String]
        let expectedContents: [String]?

        var testDescription: String { name }
    }

    private struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expected: Result<String, ReflectAnswerValidationError>

        var testDescription: String { name }
    }

    private static let budgetCases: [BudgetCase] = [
        BudgetCase(
            name: "filters blank notes and sorts chronologically",
            notes: [
                StatelessBookNoteInput(
                    id: "n2", kind: .text, content: "Second", createdAt: baseDate.addingTimeInterval(20)),
                StatelessBookNoteInput(
                    id: "blank", kind: .text, content: "   \n\t  ", createdAt: baseDate.addingTimeInterval(5)),
                StatelessBookNoteInput(
                    id: "n1", kind: .text, content: "  First  ", createdAt: baseDate.addingTimeInterval(10)),
            ],
            maxCount: 10,
            maxTotalScalars: 100,
            expectedIDs: ["n1", "n2"],
            expectedContents: ["First", "Second"]
        ),
        BudgetCase(
            name: "retains both earliest and newest notes when count limited",
            notes: [
                StatelessBookNoteInput(
                    id: "n1", kind: .text, content: "One", createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "n2", kind: .text, content: "Two", createdAt: baseDate.addingTimeInterval(2)),
                StatelessBookNoteInput(
                    id: "n3", kind: .text, content: "Three", createdAt: baseDate.addingTimeInterval(3)),
                StatelessBookNoteInput(
                    id: "n4", kind: .text, content: "Four", createdAt: baseDate.addingTimeInterval(4)),
            ],
            maxCount: 2,
            maxTotalScalars: 100,
            expectedIDs: ["n1", "n4"],
            expectedContents: nil
        ),
        BudgetCase(
            name: "skips oversized middle notes while keeping earliest and newest that fit",
            notes: [
                StatelessBookNoteInput(
                    id: "early", kind: .text, content: "aaaa", createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "huge", kind: .text, content: String(repeating: "x", count: 50),
                    createdAt: baseDate.addingTimeInterval(2)),
                StatelessBookNoteInput(
                    id: "late", kind: .text, content: "bbbb", createdAt: baseDate.addingTimeInterval(3)),
            ],
            maxCount: 10,
            maxTotalScalars: 10,
            expectedIDs: ["early", "late"],
            expectedContents: nil
        ),
        BudgetCase(
            name: "clips earliest note when every note exceeds scalar budget",
            notes: [
                StatelessBookNoteInput(
                    id: "early", kind: .text, content: "abcdefghij", createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "late", kind: .text, content: "1234567890", createdAt: baseDate.addingTimeInterval(2)),
            ],
            maxCount: 10,
            maxTotalScalars: 4,
            expectedIDs: ["early"],
            expectedContents: ["abcd"]
        ),
        BudgetCase(
            name: "deduplicates clipped note IDs keeping chronological winner",
            notes: [
                StatelessBookNoteInput(
                    id: "dup", kind: .text, content: "Older", createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "dup", kind: .text, content: "Newer", createdAt: baseDate.addingTimeInterval(2)),
                StatelessBookNoteInput(
                    id: "other", kind: .text, content: "Other", createdAt: baseDate.addingTimeInterval(3)),
            ],
            maxCount: 10,
            maxTotalScalars: 100,
            expectedIDs: ["dup", "other"],
            expectedContents: ["Older", "Other"]
        ),
        BudgetCase(
            name: "returns empty when limits are zero or negative",
            notes: [
                StatelessBookNoteInput(id: "n1", kind: .text, content: "Hello", createdAt: baseDate)
            ],
            maxCount: 0,
            maxTotalScalars: 100,
            expectedIDs: [],
            expectedContents: []
        ),
    ]

    private static let validationCases: [ValidationCase] = [
        ValidationCase(
            name: "trims valid answer", input: "  My personal example. \n", expected: .success("My personal example.")),
        ValidationCase(name: "rejects blank answer", input: "   \n  ", expected: .failure(.emptyAnswer)),
        ValidationCase(
            name: "accepts exact 4000 scalar boundary",
            input: String(repeating: "a", count: ReflectAnswerValidator.maxAnswerScalars),
            expected: .success(String(repeating: "a", count: ReflectAnswerValidator.maxAnswerScalars))
        ),
        ValidationCase(
            name: "rejects 4001 scalar answer",
            input: String(repeating: "a", count: ReflectAnswerValidator.maxAnswerScalars + 1),
            expected: .failure(.answerTooLong(max: ReflectAnswerValidator.maxAnswerScalars))
        ),
    ]

    @Test(arguments: Self.budgetCases)
    private func selectsBalancedChronologicalNotes(_ testCase: BudgetCase) {
        let result = ReflectQuestionNoteBudget.selectBalancedNotes(
            testCase.notes,
            maxCount: testCase.maxCount,
            maxTotalScalars: testCase.maxTotalScalars
        )
        #expect(result.map(\.id) == testCase.expectedIDs)
        if let expectedContents = testCase.expectedContents {
            #expect(result.map(\.content) == expectedContents)
        }
    }

    @Test
    func clipsNoteIDsTo64ScalarsAndAllowsMultipleEmptyIDs() {
        let longID = String(repeating: "n", count: 70)
        let notes = [
            StatelessBookNoteInput(
                id: "", kind: .text, content: "First", createdAt: Self.baseDate.addingTimeInterval(1)),
            StatelessBookNoteInput(
                id: "", kind: .text, content: "Second", createdAt: Self.baseDate.addingTimeInterval(2)),
            StatelessBookNoteInput(
                id: longID, kind: .voice, content: "Third", createdAt: Self.baseDate.addingTimeInterval(3)),
        ]
        let selected = ReflectQuestionNoteBudget.selectBalancedNotes(notes)
        #expect(selected.count == 3)
        #expect(selected[2].id.unicodeScalars.count == ReflectQuestionNoteBudget.maxNoteIDScalars)
    }

    @Test(arguments: Self.validationCases)
    private func validatesReflectAnswers(_ testCase: ValidationCase) {
        #expect(ReflectAnswerValidator.validateAnswer(testCase.input) == testCase.expected)
    }

    @Test
    func normalizesQuestionsByCaseWhitespaceAndScalarCap() {
        let normalized = ReflectAnswerValidator.normalizeQuestion("  How   does\nTHIS\tfeel?  ")
        #expect(normalized == "how does this feel?")

        let longQuestion = String(repeating: "q", count: ReflectAnswerValidator.maxQuestionScalars + 20)
        #expect(
            ReflectAnswerValidator.normalizeQuestion(longQuestion).unicodeScalars.count
                == ReflectAnswerValidator.maxQuestionScalars)
    }
}
