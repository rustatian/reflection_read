import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct QuoteHelpersTests {
    struct ValidationCase: Sendable {
        let name: String
        let text: String
        let location: String
        let note: String
        let expectedText: String?
        let expectedLocation: String?
        let expectedNote: String?
        let expectedError: QuoteFormValidator.ValidationError?
    }

    @Test(arguments: [
        ValidationCase(
            name: "valid quote with optional location and note",
            text: "  Generosity creates value not only for others, but also for ourselves.  ",
            location: "  p. 112 ",
            note: "  Core idea for team reviews. ",
            expectedText: "Generosity creates value not only for others, but also for ourselves.",
            expectedLocation: "p. 112",
            expectedNote: "Core idea for team reviews.",
            expectedError: nil
        ),
        ValidationCase(
            name: "blank optional fields become nil",
            text: "Focus is built by saying no.",
            location: "   ",
            note: "\n\t",
            expectedText: "Focus is built by saying no.",
            expectedLocation: nil,
            expectedNote: nil,
            expectedError: nil
        ),
        ValidationCase(
            name: "rejects whitespace-only quote text",
            text: " \n ",
            location: "p. 12",
            note: "Note",
            expectedText: nil,
            expectedLocation: nil,
            expectedNote: nil,
            expectedError: .emptyText
        ),
        ValidationCase(
            name: "rejects quote exceeding max length",
            text: String(repeating: "a", count: QuoteFormValidator.maxQuoteTextLength + 1),
            location: "",
            note: "",
            expectedText: nil,
            expectedLocation: nil,
            expectedNote: nil,
            expectedError: .textTooLong(max: QuoteFormValidator.maxQuoteTextLength)
        ),
        ValidationCase(
            name: "rejects location exceeding max length",
            text: "Valid quote",
            location: String(repeating: "9", count: QuoteFormValidator.maxLocationLength + 1),
            note: "",
            expectedText: nil,
            expectedLocation: nil,
            expectedNote: nil,
            expectedError: .locationTooLong(max: QuoteFormValidator.maxLocationLength)
        ),
        ValidationCase(
            name: "rejects personal note exceeding max length",
            text: "Valid quote",
            location: "",
            note: String(repeating: "n", count: QuoteFormValidator.maxPersonalNoteLength + 1),
            expectedText: nil,
            expectedLocation: nil,
            expectedNote: nil,
            expectedError: .noteTooLong(max: QuoteFormValidator.maxPersonalNoteLength)
        ),
    ])
    func validatesQuoteFormFields(_ testCase: ValidationCase) {
        let result = QuoteFormValidator.validate(
            text: testCase.text,
            location: testCase.location,
            note: testCase.note
        )
        switch (result, testCase.expectedError) {
        case let (.success(validated), nil):
            #expect(validated.text == testCase.expectedText)
            #expect(validated.location == testCase.expectedLocation)
            #expect(validated.note == testCase.expectedNote)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected validation result for \(testCase.name): \(result)")
        }
    }

    struct DisplayLocationCase: Sendable {
        let raw: String?
        let expected: String?
    }

    @Test(arguments: [
        DisplayLocationCase(raw: "112", expected: "p. 112"),
        DisplayLocationCase(raw: " p. 112 ", expected: "p. 112"),
        DisplayLocationCase(raw: "Ch. 4", expected: "Ch. 4"),
        DisplayLocationCase(raw: "   ", expected: nil),
        DisplayLocationCase(raw: nil, expected: nil),
    ])
    func formatsDisplayLocation(_ testCase: DisplayLocationCase) {
        #expect(QuoteFormValidator.formatDisplayLocation(testCase.raw) == testCase.expected)
    }

    @Test
    func formatsDisplayQuoteWithoutDoubleQuoting() {
        #expect(QuoteFormValidator.formatDisplayQuote("Simple line") == "“Simple line”")
        #expect(QuoteFormValidator.formatDisplayQuote("“Already quoted”") == "“Already quoted”")
        #expect(QuoteFormValidator.formatDisplayQuote("\"ASCII quoted\"") == "\"ASCII quoted\"")
        #expect(QuoteFormValidator.formatDisplayQuote("   ") == "")
    }

    @Test
    func sortsQuotesByNewestOldestAndLocation() {
        let bookID = "01950000-0000-7000-8000-000000000901"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let quoteMiddle = LocalQuote(
            id: "01950000-0000-7000-8000-000000000911",
            userBookID: bookID,
            text: "Middle date without location",
            location: nil,
            createdAt: baseDate.addingTimeInterval(60)
        )
        let quoteNewestPage112 = LocalQuote(
            id: "01950000-0000-7000-8000-000000000912",
            userBookID: bookID,
            text: "Newest page 112",
            location: "p. 112",
            createdAt: baseDate.addingTimeInterval(120)
        )
        let quoteOldestPage12 = LocalQuote(
            id: "01950000-0000-7000-8000-000000000913",
            userBookID: bookID,
            text: "Oldest page 12",
            location: "p. 12",
            createdAt: baseDate
        )

        let quotes = [quoteMiddle, quoteNewestPage112, quoteOldestPage12]

        #expect(BookQuotesSort.newest.sort(quotes).map(\.id) == [quoteNewestPage112.id, quoteMiddle.id, quoteOldestPage12.id])
        #expect(BookQuotesSort.oldest.sort(quotes).map(\.id) == [quoteOldestPage12.id, quoteMiddle.id, quoteNewestPage112.id])
        #expect(BookQuotesSort.location.sort(quotes).map(\.id) == [quoteOldestPage12.id, quoteNewestPage112.id, quoteMiddle.id])
    }
}
