import Foundation
import ReflectionReadCore

struct DismissedReflectQuestionStore {
    private static let keyPrefix = "dismissedReflectQuestions.book."
    private static let bookIDsKey = "dismissedReflectQuestions.bookIDs"

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func questions(for bookID: String) -> [String] {
        let cleanBookID = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBookID.isEmpty else { return [] }
        return userDefaults.stringArray(forKey: storageKey(for: cleanBookID)) ?? []
    }

    func record(_ question: String, for bookID: String) {
        let cleanBookID = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBookID.isEmpty else { return }

        let clipped = ReflectAnswerValidator.clipScalars(
            question.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: ReflectAnswerValidator.maxQuestionScalars
        )
        let normalized = ReflectAnswerValidator.normalizeQuestion(clipped)
        guard !clipped.isEmpty, !normalized.isEmpty else { return }

        var existing = questions(for: cleanBookID)
        existing.removeAll { ReflectAnswerValidator.normalizeQuestion($0) == normalized }
        existing.append(clipped)
        if existing.count > ReflectAnswerValidator.maxDismissedQuestionsPerBook {
            existing = Array(existing.suffix(ReflectAnswerValidator.maxDismissedQuestionsPerBook))
        }

        userDefaults.set(existing, forKey: storageKey(for: cleanBookID))
        var bookIDs = Set(userDefaults.stringArray(forKey: Self.bookIDsKey) ?? [])
        bookIDs.insert(cleanBookID)
        userDefaults.set(Array(bookIDs).sorted(), forKey: Self.bookIDsKey)
    }

    func clear(bookID: String) {
        let cleanBookID = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBookID.isEmpty else { return }
        userDefaults.removeObject(forKey: storageKey(for: cleanBookID))

        var bookIDs = Set(userDefaults.stringArray(forKey: Self.bookIDsKey) ?? [])
        if bookIDs.remove(cleanBookID) != nil {
            if bookIDs.isEmpty {
                userDefaults.removeObject(forKey: Self.bookIDsKey)
            } else {
                userDefaults.set(Array(bookIDs).sorted(), forKey: Self.bookIDsKey)
            }
        }
    }

    func clearAll() {
        let bookIDs = userDefaults.stringArray(forKey: Self.bookIDsKey) ?? []
        for bookID in bookIDs {
            userDefaults.removeObject(forKey: storageKey(for: bookID))
        }
        userDefaults.removeObject(forKey: Self.bookIDsKey)
    }

    private func storageKey(for bookID: String) -> String {
        Self.keyPrefix + bookID
    }
}
