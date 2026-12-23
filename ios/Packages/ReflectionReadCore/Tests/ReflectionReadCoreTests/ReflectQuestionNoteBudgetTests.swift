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

    private struct LimitPair: Sendable, CustomTestStringConvertible {
        let maxCount: Int
        let maxTotalScalars: Int

        var testDescription: String { "maxCount=\(maxCount), maxTotalScalars=\(maxTotalScalars)" }
    }

    private struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expected: Result<String, ReflectAnswerValidationError>

        var testDescription: String { name }
    }

    private static let longPrefix = String(repeating: "p", count: 64)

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
            name: "sorts nil createdAt before dated notes and breaks ties by id",
            notes: [
                StatelessBookNoteInput(id: "b", kind: .text, content: "Tie B", createdAt: baseDate),
                StatelessBookNoteInput(id: "z-nil", kind: .text, content: "Nil Z", createdAt: nil),
                StatelessBookNoteInput(id: "a", kind: .text, content: "Tie A", createdAt: baseDate),
                StatelessBookNoteInput(id: "a-nil", kind: .text, content: "Nil A", createdAt: nil),
            ],
            maxCount: 10,
            maxTotalScalars: 100,
            expectedIDs: ["a-nil", "z-nil", "a", "b"],
            expectedContents: ["Nil A", "Nil Z", "Tie A", "Tie B"]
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
            name: "accepts exact maxTotalScalars equality using multibyte and multi-scalar Unicode",
            notes: [
                StatelessBookNoteInput(
                    id: "n1", kind: .text, content: "e\u{0301}ą", createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "n2", kind: .text, content: "aa", createdAt: baseDate.addingTimeInterval(2)),
            ],
            maxCount: 10,
            maxTotalScalars: 5,
            expectedIDs: ["n1", "n2"],
            expectedContents: ["e\u{0301}ą", "aa"]
        ),
        BudgetCase(
            name: "clips earliest note by Unicode scalar count when every note exceeds budget",
            notes: [
                StatelessBookNoteInput(
                    id: "early", kind: .text, content: "e\u{0301}👨‍👩‍👧‍👦",
                    createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "late", kind: .text, content: "1234567890", createdAt: baseDate.addingTimeInterval(2)),
            ],
            maxCount: 10,
            maxTotalScalars: 3,
            expectedIDs: ["early"],
            expectedContents: ["e\u{0301}👨"]
        ),
        BudgetCase(
            name: "deduplicates clipped >64-scalar note IDs sharing the same prefix keeping chronological winner",
            notes: [
                StatelessBookNoteInput(
                    id: "\(longPrefix)-first", kind: .text, content: "Older",
                    createdAt: baseDate.addingTimeInterval(1)),
                StatelessBookNoteInput(
                    id: "\(longPrefix)-second", kind: .text, content: "Newer",
                    createdAt: baseDate.addingTimeInterval(2)),
                StatelessBookNoteInput(
                    id: "other", kind: .text, content: "Other", createdAt: baseDate.addingTimeInterval(3)),
            ],
            maxCount: 10,
            maxTotalScalars: 100,
            expectedIDs: [longPrefix, "other"],
            expectedContents: ["Older", "Other"]
        ),
        BudgetCase(
            name: "returns empty for empty and all-blank note arrays",
            notes: [
                StatelessBookNoteInput(id: "b1", kind: .text, content: "", createdAt: baseDate),
                StatelessBookNoteInput(id: "b2", kind: .voice, content: "  \n\t ", createdAt: baseDate),
            ],
            maxCount: 10,
            maxTotalScalars: 100,
            expectedIDs: [],
            expectedContents: []
        ),
    ]

    private static let nonPositiveLimits: [LimitPair] = [
        LimitPair(maxCount: 0, maxTotalScalars: 100),
        LimitPair(maxCount: -1, maxTotalScalars: 100),
        LimitPair(maxCount: 10, maxTotalScalars: 0),
        LimitPair(maxCount: 10, maxTotalScalars: -5),
    ]

    private static let validationCases: [ValidationCase] = [
        ValidationCase(
            name: "trims valid answer", input: "  My personal example. \n", expected: .success("My personal example.")),
        ValidationCase(name: "rejects empty string", input: "", expected: .failure(.emptyAnswer)),
        ValidationCase(name: "rejects whitespace-only answer", input: "   \n  ", expected: .failure(.emptyAnswer)),
        ValidationCase(
            name: "accepts exact 4000 scalar boundary with surrounding whitespace",
            input: "  " + String(repeating: "ą", count: ReflectAnswerValidator.maxAnswerScalars) + "\n ",
            expected: .success(String(repeating: "ą", count: ReflectAnswerValidator.maxAnswerScalars))
        ),
        ValidationCase(
            name: "rejects 4001 scalar answer using combining marks",
            input: "e\u{0301}" + String(repeating: "a", count: ReflectAnswerValidator.maxAnswerScalars - 1),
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

    @Test(arguments: Self.nonPositiveLimits)
    private func returnsEmptyForZeroOrNegativeLimits(_ limits: LimitPair) {
        let notes = [
            StatelessBookNoteInput(id: "n1", kind: .text, content: "Hello", createdAt: Self.baseDate)
        ]
        #expect(
            ReflectQuestionNoteBudget.selectBalancedNotes(
                notes,
                maxCount: limits.maxCount,
                maxTotalScalars: limits.maxTotalScalars
            ).isEmpty
        )
    }

    @Test
    func clipsNoteIDsTo64ScalarsAllowsBlankIDsAndHonorsDefault200Cap() {
        let longID = String(repeating: "ą", count: 70)
        let expectedID = String(repeating: "ą", count: ReflectQuestionNoteBudget.maxNoteIDScalars)
        var notes: [StatelessBookNoteInput] = [
            StatelessBookNoteInput(
                id: "", kind: .text, content: "First", createdAt: Self.baseDate.addingTimeInterval(1)),
            StatelessBookNoteInput(
                id: "   ", kind: .text, content: "Second", createdAt: Self.baseDate.addingTimeInterval(2)),
            StatelessBookNoteInput(
                id: longID, kind: .voice, content: "Third", createdAt: Self.baseDate.addingTimeInterval(3)),
        ]
        for index in 4...205 {
            notes.append(
                StatelessBookNoteInput(
                    id: "n-\(index)",
                    kind: .text,
                    content: "Note \(index)",
                    createdAt: Self.baseDate.addingTimeInterval(Double(index))
                )
            )
        }

        let selected = ReflectQuestionNoteBudget.selectBalancedNotes(notes)
        #expect(selected.count == ReflectQuestionNoteBudget.maxNotesPerRequest)
        #expect(selected[0].id.isEmpty)
        #expect(selected[1].id.isEmpty)
        #expect(selected[2].id == expectedID)
        #expect(selected.last?.id == "n-205")
    }

    @Test
    func clipsScalarsWithZeroNegativeExactAndUnicodeInputs() {
        #expect(ReflectAnswerValidator.clipScalars("abc", limit: 0).isEmpty)
        #expect(ReflectAnswerValidator.clipScalars("abc", limit: -3).isEmpty)
        #expect(ReflectAnswerValidator.clipScalars("ąęć", limit: 3) == "ąęć")
        #expect(ReflectAnswerValidator.clipScalars("e\u{0301}x", limit: 2) == "e\u{0301}")
        #expect(ReflectAnswerValidator.answerWarningThreshold == 3_600)
        #expect(ReflectAnswerValidator.trimmedScalarCount("  e\u{0301}ą  ") == 3)
    }

    @Test(arguments: Self.validationCases)
    private func validatesReflectAnswers(_ testCase: ValidationCase) {
        #expect(ReflectAnswerValidator.validateAnswer(testCase.input) == testCase.expected)
    }

    @Test
    func normalizesAndSanitizesQuestionsCollapsingWhitespaceBeforeClipping() throws {
        #expect(ReflectAnswerValidator.sanitizeQuestion("   \n\t  ") == nil)
        #expect(ReflectAnswerValidator.normalizeQuestion("   \n\t  ").isEmpty)

        let compact = String(repeating: "ą", count: 398) + " b"
        let spaced = "   " + String(repeating: "ą", count: 398) + "     B   "
        #expect(spaced.unicodeScalars.count > ReflectAnswerValidator.maxQuestionScalars)
        #expect(ReflectAnswerValidator.normalizeQuestion(spaced) == ReflectAnswerValidator.normalizeQuestion(compact))

        let sanitized = try #require(ReflectAnswerValidator.sanitizeQuestion(spaced))
        #expect(sanitized.normalized == compact)
        #expect(sanitized.clipped.unicodeScalars.count == ReflectAnswerValidator.maxQuestionScalars)
        #expect(ReflectAnswerValidator.normalizeQuestion(sanitized.clipped) == sanitized.normalized)

        // When clipping lands on a collapsed space at the limit, trailing whitespace is trimmed.
        let boundaryRaw = String(repeating: "a", count: ReflectAnswerValidator.maxQuestionScalars - 1) + "    Z"
        let boundarySanitized = try #require(ReflectAnswerValidator.sanitizeQuestion(boundaryRaw))
        let expectedBoundary = String(repeating: "a", count: ReflectAnswerValidator.maxQuestionScalars - 1)
        #expect(boundarySanitized.clipped == expectedBoundary)
        #expect(boundarySanitized.normalized == expectedBoundary)
        #expect(ReflectAnswerValidator.normalizeQuestion(boundarySanitized.clipped) == boundarySanitized.normalized)

        let exact400 = String(repeating: "q", count: ReflectAnswerValidator.maxQuestionScalars)
        let over401 = exact400 + "z"
        #expect(ReflectAnswerValidator.normalizeQuestion(exact400) == exact400)
        #expect(ReflectAnswerValidator.normalizeQuestion(over401) == exact400)
    }
}
