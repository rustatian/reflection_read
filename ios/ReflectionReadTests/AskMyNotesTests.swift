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
            name: "accepts multi-scalar emoji within unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 142),
            expected: String(repeating: "👨‍👩‍👧‍👦", count: 142),
            expectedError: nil
        ),
        QuestionCase(
            name: "rejects multi-scalar emoji exceeding unicode scalar budget",
            raw: String(repeating: "👨‍👩‍👧‍👦", count: 143),
            expected: nil,
            expectedError: .questionTooLong(max: AskMyNotesValidation.maxQuestionLength)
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
        let customIDs: [String]?
        let contents: [String]
        let timestamps: [TimeInterval]?
        let maxCount: Int
        let maxTotalCharacters: Int
        let expectedSelectedIDs: [String]

        init(
            name: String,
            customIDs: [String]? = nil,
            contents: [String],
            timestamps: [TimeInterval]? = nil,
            maxCount: Int,
            maxTotalCharacters: Int,
            expectedSelectedIDs: [String]
        ) {
            self.name = name
            self.customIDs = customIDs
            self.contents = contents
            self.timestamps = timestamps
            self.maxCount = maxCount
            self.maxTotalCharacters = maxTotalCharacters
            self.expectedSelectedIDs = expectedSelectedIDs
        }

        var testDescription: String { name }
    }

    @Test(arguments: [
        BudgetSelectionCase(
            name: "drops blank notes and keeps newest within maxCount in chronological order",
            contents: ["Oldest note", "  ", "Middle note", "Newest note"],
            maxCount: 2,
            maxTotalCharacters: 1_000,
            expectedSelectedIDs: ["note-2", "note-3"]
        ),
        BudgetSelectionCase(
            name: "drops older notes exceeding character budget while keeping newest",
            contents: ["1234567890", "abcdefghij", "klmno"],
            maxCount: 10,
            maxTotalCharacters: 15,
            expectedSelectedIDs: ["note-1", "note-2"]
        ),
        BudgetSelectionCase(
            name: "skips oversized middle note that breaks remaining budget while keeping smaller older note",
            contents: ["old", "oversized-middle-note", "new"],
            maxCount: 10,
            maxTotalCharacters: 10,
            expectedSelectedIDs: ["note-0", "note-2"]
        ),
        BudgetSelectionCase(
            name: "retains chronological ties by deterministic id order",
            customIDs: ["note-b", "note-a"],
            contents: ["Beta", "Alpha"],
            timestamps: [0, 0],
            maxCount: 2,
            maxTotalCharacters: 100,
            expectedSelectedIDs: ["note-a", "note-b"]
        ),
        BudgetSelectionCase(
            name: "keeps lexicographically last note id when maxCount = 1 splits equal timestamps",
            customIDs: ["note-b", "note-a"],
            contents: ["Beta", "Alpha"],
            timestamps: [0, 0],
            maxCount: 1,
            maxTotalCharacters: 100,
            expectedSelectedIDs: ["note-b"]
        ),
        BudgetSelectionCase(
            name: "returns empty array when maxCount or maxTotalCharacters is zero or negative",
            contents: ["Note"],
            maxCount: 0,
            maxTotalCharacters: 100,
            expectedSelectedIDs: []
        ),
        BudgetSelectionCase(
            name: "returns empty array when maxTotalCharacters is non-positive",
            contents: ["Note"],
            maxCount: 5,
            maxTotalCharacters: 0,
            expectedSelectedIDs: []
        ),
    ])
    func selectsNotesWithinBudgetPreservingNewestChronological(_ testCase: BudgetSelectionCase) {
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let items = testCase.contents.enumerated().map { index, content in
            let offset = testCase.timestamps?[index] ?? Double(index * 60)
            let id = testCase.customIDs?[index] ?? "note-\(index)"
            return AskBookNoteInput(
                id: id,
                kind: .text,
                content: content,
                createdAt: baseDate.addingTimeInterval(offset)
            )
        }

        let selected = AskMyNotesValidation.selectNotesWithinBudget(
            items,
            maxCount: testCase.maxCount,
            maxTotalCharacters: testCase.maxTotalCharacters
        )

        #expect(selected.map(\.id) == testCase.expectedSelectedIDs)
    }

    @Test
    func clipsSingleOversizedNewestNoteByUnicodeScalarBudget() {
        let oversizedASCII = String(repeating: "x", count: 50)
        let asciiSelected = AskMyNotesValidation.selectNotesWithinBudget(
            [AskBookNoteInput(id: "big", kind: .text, content: oversizedASCII, createdAt: Date())],
            maxCount: 5,
            maxTotalCharacters: 20
        )

        #expect(asciiSelected.count == 1)
        #expect(asciiSelected.first?.content.unicodeScalars.count == 20)

        let familyEmoji = "👨‍👩‍👧‍👦"
        let oversizedEmoji = String(repeating: familyEmoji, count: 5)
        let emojiSelected = AskMyNotesValidation.selectNotesWithinBudget(
            [AskBookNoteInput(id: "emoji", kind: .text, content: oversizedEmoji, createdAt: Date())],
            maxCount: 5,
            maxTotalCharacters: 14
        )

        #expect(emojiSelected.count == 1)
        #expect(emojiSelected.first?.content == String(repeating: familyEmoji, count: 2))
        #expect(emojiSelected.first?.content.unicodeScalars.count == 14)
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
        HistoryTrimCase(
            name: "clips multi-scalar emoji turn using unicode scalar count",
            turns: [
                StatelessChatTurnInput(role: .user, content: String(repeating: "👨‍👩‍👧‍👦", count: 4))
            ],
            maxTurns: 8,
            maxTurnChars: 14,
            maxTotalChars: 100,
            expectedContents: [String(repeating: "👨‍👩‍👧‍👦", count: 2)]
        ),
        HistoryTrimCase(
            name: "returns empty array when maxTurns is zero",
            turns: [StatelessChatTurnInput(role: .user, content: "Hello")],
            maxTurns: 0,
            maxTurnChars: 100,
            maxTotalChars: 100,
            expectedContents: []
        ),
        HistoryTrimCase(
            name: "returns empty array when maxTurnChars is zero",
            turns: [StatelessChatTurnInput(role: .user, content: "Hello")],
            maxTurns: 4,
            maxTurnChars: 0,
            maxTotalChars: 100,
            expectedContents: []
        ),
        HistoryTrimCase(
            name: "returns empty array when maxTotalChars is zero",
            turns: [StatelessChatTurnInput(role: .user, content: "Hello")],
            maxTurns: 4,
            maxTurnChars: 100,
            maxTotalChars: 0,
            expectedContents: []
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

    struct DayDividerCase: Sendable, CustomTestStringConvertible {
        let name: String
        let targetComponents: DateComponents
        let nowComponents: DateComponents
        let expectedLabel: String

        var testDescription: String { name }
    }

    @Test(arguments: [
        DayDividerCase(
            name: "same calendar day renders Today",
            targetComponents: DateComponents(year: 2026, month: 12, day: 16, hour: 8, minute: 15),
            nowComponents: DateComponents(year: 2026, month: 12, day: 16, hour: 21, minute: 45),
            expectedLabel: "Today"
        ),
        DayDividerCase(
            name: "previous calendar day renders Yesterday",
            targetComponents: DateComponents(year: 2026, month: 12, day: 15, hour: 23, minute: 30),
            nowComponents: DateComponents(year: 2026, month: 12, day: 16, hour: 1, minute: 5),
            expectedLabel: "Yesterday"
        ),
        DayDividerCase(
            name: "older date in same year renders abbreviated date",
            targetComponents: DateComponents(year: 2026, month: 12, day: 12, hour: 10, minute: 0),
            nowComponents: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 0),
            expectedLabel: ""
        ),
        DayDividerCase(
            name: "previous year date renders abbreviated date with year",
            targetComponents: DateComponents(year: 2025, month: 12, day: 31, hour: 23, minute: 59),
            nowComponents: DateComponents(year: 2026, month: 1, day: 2, hour: 9, minute: 0),
            expectedLabel: ""
        ),
    ])
    func formatsDayDividerLabels(_ testCase: DayDividerCase) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let targetDate = try #require(calendar.date(from: testCase.targetComponents))
        let nowDate = try #require(calendar.date(from: testCase.nowComponents))

        let actual = targetDate.readerDayDividerLabel(now: nowDate, calendar: calendar)
        if testCase.expectedLabel.isEmpty {
            var expectedStyle = Date.FormatStyle.dateTime.month(.abbreviated).day().year()
            expectedStyle.calendar = calendar
            expectedStyle.timeZone = calendar.timeZone
            let expectedFormatted = targetDate.formatted(expectedStyle)
            #expect(actual == expectedFormatted)
        } else {
            #expect(actual == testCase.expectedLabel)
        }
    }

    @Test
    func initializesAskMyNotesMessageFromPersistedModel() {
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let quotes = [
            AskBookNotesQuote(noteID: "note-1", quote: "Boundaries sustain generosity.")
        ]
        let localMessage = LocalAskNoteMessage(
            id: "msg-1",
            userBookID: "book-1",
            role: .assistant,
            text: "You highlighted boundaries.",
            directQuotes: quotes,
            relatedNoteIDs: ["note-1"],
            insufficientNotes: true,
            createdAt: createdAt,
            updatedAt: createdAt
        )

        let message = AskMyNotesMessage(localMessage: localMessage)
        #expect(message.id == "msg-1")
        #expect(message.role == .assistant)
        #expect(message.text == "You highlighted boundaries.")
        #expect(message.directQuotes == quotes)
        #expect(message.relatedNoteIDs == ["note-1"])
        #expect(message.insufficientNotes)
        #expect(message.createdAt == createdAt)
    }
}
