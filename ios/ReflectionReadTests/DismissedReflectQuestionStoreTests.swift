import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct DismissedReflectQuestionStoreTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "dismissed-reflect-questions-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @Test
    func recordsDeduplicatesAndCapsAtTwentyQuestionsPerBook() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = DismissedReflectQuestionStore(userDefaults: defaults)

        for index in 1...25 {
            store.record("Question \(index)?", for: "book-1")
        }
        // Re-recording an existing question with different case/spacing moves it to the most-recent slot.
        store.record("  question   10? ", for: "book-1")

        let stored = store.questions(for: "book-1")
        #expect(stored.count == ReflectAnswerValidator.maxDismissedQuestionsPerBook)
        #expect(stored.contains("Question 1?") == false)
        #expect(stored.contains("Question 5?") == false)
        #expect(stored.first == "Question 6?")
        #expect(stored.last == "question   10?")
    }

    @Test
    func clearsOneBookAndClearsAllTrackedBooks() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = DismissedReflectQuestionStore(userDefaults: defaults)

        store.record("Book A question?", for: "book-a")
        store.record("Book B question?", for: "book-b")
        store.record("Book C question?", for: "book-c")

        store.clear(bookID: "book-a")
        #expect(store.questions(for: "book-a").isEmpty)
        #expect(store.questions(for: "book-b") == ["Book B question?"])

        store.clearAll()
        #expect(store.questions(for: "book-b").isEmpty)
        #expect(store.questions(for: "book-c").isEmpty)
    }

    @Test
    func ignoresBlankQuestionOrBookIDAndDeduplicatesNear400Scalars() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = DismissedReflectQuestionStore(userDefaults: defaults)

        store.record("   ", for: "book-1")
        store.record("Valid?", for: "  ")
        #expect((defaults.persistentDomain(forName: suiteName) ?? [:]).isEmpty)

        let compact = String(repeating: "w", count: 398) + " z"
        let spaced = "   " + String(repeating: "w", count: 398) + "    Z   "
        store.record(compact, for: "book-1")
        store.record(spaced, for: "book-1")

        let compactFirst = store.questions(for: "book-1")
        #expect(compactFirst.count == 1)
        #expect(compactFirst[0].unicodeScalars.count == ReflectAnswerValidator.maxQuestionScalars)
        #expect(
            ReflectAnswerValidator.normalizeQuestion(compactFirst[0])
                == ReflectAnswerValidator.normalizeQuestion(compact)
        )

        store.clear(bookID: "book-1")
        store.record(spaced, for: "book-1")
        store.record(compact, for: "book-1")

        let spacedFirst = store.questions(for: "book-1")
        #expect(spacedFirst.count == 1)
        #expect(spacedFirst[0].unicodeScalars.count == ReflectAnswerValidator.maxQuestionScalars)
        #expect(
            ReflectAnswerValidator.normalizeQuestion(spacedFirst[0])
                == ReflectAnswerValidator.normalizeQuestion(compact)
        )
    }
}
