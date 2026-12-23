import Foundation

public enum ReflectAnswerValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyAnswer
    case answerTooLong(max: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyAnswer:
            "Enter your answer before saving."
        case let .answerTooLong(max):
            "Keep your answer within \(max) characters."
        }
    }
}
