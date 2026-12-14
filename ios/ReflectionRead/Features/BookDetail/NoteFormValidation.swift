import Foundation

enum NoteValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyContent
    case contentTooLong

    var errorDescription: String? {
        switch self {
        case .emptyContent:
            "Enter a thought before saving."
        case .contentTooLong:
            "Notes must be 20,000 characters or fewer."
        }
    }
}

enum NoteFormValidator {
    static let maxNoteContentLength = 20_000

    static func validate(_ raw: String) -> Result<String, NoteValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.emptyContent)
        }
        if trimmed.unicodeScalars.count > maxNoteContentLength {
            return .failure(.contentTooLong)
        }
        return .success(trimmed)
    }
}
