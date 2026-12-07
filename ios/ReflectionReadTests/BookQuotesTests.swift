import Foundation
import ReflectionReadCore
import SwiftData
import Testing
@testable import ReflectionRead

struct BookQuotesTests {
    struct ValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let location: String
        let note: String
        let expectedText: String?
        let expectedLocation: String?
        let expectedNote: String?
        let expectedError: QuoteFormValidator.ValidationError?

        var testDescription: String { name }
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
            name: "accepts exact maximum field lengths",
            text: String(repeating: "a", count: QuoteFormValidator.maxQuoteTextLength),
            location: String(repeating: "b", count: QuoteFormValidator.maxLocationLength),
            note: String(repeating: "c", count: QuoteFormValidator.maxPersonalNoteLength),
            expectedText: String(repeating: "a", count: QuoteFormValidator.maxQuoteTextLength),
            expectedLocation: String(repeating: "b", count: QuoteFormValidator.maxLocationLength),
            expectedNote: String(repeating: "c", count: QuoteFormValidator.maxPersonalNoteLength),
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

    struct DisplayLocationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String?
        let expected: String?

        var testDescription: String { name }
    }

    @Test(arguments: [
        DisplayLocationCase(name: "numeric page gets p. prefix", raw: "112", expected: "p. 112"),
        DisplayLocationCase(name: "trims surrounding whitespace around prefixed page", raw: " p. 112 ", expected: "p. 112"),
        DisplayLocationCase(name: "keeps non-numeric chapter label intact", raw: "Ch. 4", expected: "Ch. 4"),
        DisplayLocationCase(name: "whitespace-only returns nil", raw: "   ", expected: nil),
        DisplayLocationCase(name: "nil returns nil", raw: nil, expected: nil),
    ])
    func formatsDisplayLocation(_ testCase: DisplayLocationCase) {
        #expect(QuoteFormValidator.formatDisplayLocation(testCase.raw) == testCase.expected)
    }

    struct DisplayQuoteCase: Sendable, CustomTestStringConvertible {
        let name: String
        let raw: String
        let expected: String

        var testDescription: String { name }
    }

    @Test(arguments: [
        DisplayQuoteCase(name: "wraps plain quote text in typographic quotes", raw: "Simple line", expected: "“Simple line”"),
        DisplayQuoteCase(name: "preserves existing typographic quotes", raw: "“Already quoted”", expected: "“Already quoted”"),
        DisplayQuoteCase(name: "preserves existing ASCII double quotes", raw: "\"ASCII quoted\"", expected: "\"ASCII quoted\""),
        DisplayQuoteCase(name: "trims blank quote text to empty string", raw: "   ", expected: ""),
    ])
    func formatsDisplayQuoteWithoutDoubleQuoting(_ testCase: DisplayQuoteCase) {
        #expect(QuoteFormValidator.formatDisplayQuote(testCase.raw) == testCase.expected)
    }

    @Test
    func sortsQuotesByNewestOldestAndLocationIncludingFormattedPagesAndTies() {
        let bookID = "01950000-0000-7000-8000-000000000901"
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let quoteMiddleNoLocation = LocalQuote(
            id: "01950000-0000-7000-8000-000000000911",
            userBookID: bookID,
            text: "Middle date without location",
            location: nil,
            createdAt: baseDate.addingTimeInterval(60)
        )
        let quoteNewestRawPage12 = LocalQuote(
            id: "01950000-0000-7000-8000-000000000912",
            userBookID: bookID,
            text: "Newest numeric 12 (displays as p. 12)",
            location: "12",
            createdAt: baseDate.addingTimeInterval(120)
        )
        let quoteSameTimeTieB = LocalQuote(
            id: "01950000-0000-7000-8000-000000000914",
            userBookID: bookID,
            text: "Tie page 5 newer id",
            location: "p. 5",
            createdAt: baseDate
        )
        let quoteSameTimeTieA = LocalQuote(
            id: "01950000-0000-7000-8000-000000000913",
            userBookID: bookID,
            text: "Tie page 5 older id",
            location: "p. 5",
            createdAt: baseDate
        )

        let quotes = [quoteMiddleNoLocation, quoteNewestRawPage12, quoteSameTimeTieA, quoteSameTimeTieB]

        #expect(BookQuotesSort.newest.sort(quotes).map(\.id) == [
            quoteNewestRawPage12.id,
            quoteMiddleNoLocation.id,
            quoteSameTimeTieB.id,
            quoteSameTimeTieA.id,
        ])
        #expect(BookQuotesSort.oldest.sort(quotes).map(\.id) == [
            quoteSameTimeTieA.id,
            quoteSameTimeTieB.id,
            quoteMiddleNoLocation.id,
            quoteNewestRawPage12.id,
        ])
        #expect(BookQuotesSort.location.sort(quotes).map(\.id) == [
            quoteSameTimeTieB.id,
            quoteSameTimeTieA.id,
            quoteNewestRawPage12.id,
            quoteMiddleNoLocation.id,
        ])
    }

    struct ReaderTimestampCase: Sendable, CustomTestStringConvertible {
        let name: String
        let date: Date

        var testDescription: String { name }
    }

    @Test(arguments: [
        ReaderTimestampCase(name: "standard afternoon timestamp", date: Date(timeIntervalSince1970: 1_800_000_000)),
        ReaderTimestampCase(name: "unix epoch boundary", date: Date(timeIntervalSince1970: 0)),
        ReaderTimestampCase(name: "midnight transition", date: Date(timeIntervalSince1970: 1_735_689_600)),
        ReaderTimestampCase(name: "leap day timestamp", date: Date(timeIntervalSince1970: 1_709_212_530)),
    ])
    func readerTimestampMatchesReferenceDateFormatStyles(_ testCase: ReaderTimestampCase) {
        let expectedDate = testCase.date.formatted(.dateTime.month(.abbreviated).day().year())
        let expectedTime = testCase.date.formatted(.dateTime.hour().minute())
        #expect(testCase.date.readerTimestamp == "\(expectedDate) · \(expectedTime)")
    }
}
