import Foundation

public enum ReflectAnswerValidator {
    public static let maxQuestionScalars = 400
    public static let maxAnswerScalars = 4_000
    public static let answerWarningThreshold = maxAnswerScalars - 400
    public static let maxPreviousQuestions = 50
    public static let maxPriorAnswers = 20
    public static let maxPriorAnswerCombinedScalars = 30_000
    public static let maxDismissedQuestionsPerBook = 20
    public static let maxBookTitleScalars = 300
    public static let maxBookAuthorScalars = 200
    public static let maxReflectAnswerIDScalars = 64

    public static func trimmedScalarCount(_ raw: String) -> Int {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    public static func validateAnswer(_ raw: String) -> Result<String, ReflectAnswerValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyAnswer)
        }
        guard trimmed.unicodeScalars.count <= maxAnswerScalars else {
            return .failure(.answerTooLong(max: maxAnswerScalars))
        }
        return .success(trimmed)
    }

    public static func clipScalars(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.unicodeScalars.count > limit else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    public static func normalizeQuestion(_ raw: String) -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return clipScalars(collapsed, limit: maxQuestionScalars)
    }

    public static func sanitizeQuestion(_ raw: String) -> (clipped: String, normalized: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clipped: String =
            if trimmed.unicodeScalars.count <= maxQuestionScalars {
                trimmed
            } else {
                clipScalars(
                    trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                    limit: maxQuestionScalars
                )
                .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        let normalized = normalizeQuestion(clipped)
        guard !normalized.isEmpty else { return nil }
        return (clipped, normalized)
    }
}
