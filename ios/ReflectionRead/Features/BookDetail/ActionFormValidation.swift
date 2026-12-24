import Foundation
import ReflectionReadCore

enum ActionValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyText
    case textTooLong

    var errorDescription: String? {
        switch self {
        case .emptyText:
            "Enter an action before saving."
        case .textTooLong:
            "Actions must be 500 characters or fewer."
        }
    }
}

enum ActionFormValidator {
    static let maxActionLength = ActionOptionValidator.maxActionScalars

    static func validate(text: String) -> Result<String, ActionValidationError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.emptyText)
        }
        if trimmed.unicodeScalars.count > maxActionLength {
            return .failure(.textTooLong)
        }
        return .success(trimmed)
    }
}
