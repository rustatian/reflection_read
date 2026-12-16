import CryptoKit
import Foundation

/// Validation, default title derivation, and deterministic legacy thread IDs for Ask My Notes chats.
public enum AskMyNotesThreadTitle: Sendable {
    public static let maxLength = 80
    public static let fallbackTitle = "New chat"
    public static let legacyFallbackTitle = "Previous chat"

    public enum ValidationError: LocalizedError, Equatable, Sendable {
        case empty
        case tooLong(max: Int)

        public var errorDescription: String? {
            switch self {
            case .empty:
                "Enter a chat title."
            case let .tooLong(max):
                "Keep the chat title within \(max) characters."
            }
        }
    }

    public static func validate(_ raw: String) -> Result<String, ValidationError> {
        let normalized = normalizedWhitespace(raw)
        guard !normalized.isEmpty else {
            return .failure(.empty)
        }
        guard normalized.unicodeScalars.count <= maxLength else {
            return .failure(.tooLong(max: maxLength))
        }
        return .success(normalized)
    }

    public static func defaultTitle(from question: String) -> String {
        let normalized = normalizedWhitespace(question)
        guard !normalized.isEmpty else {
            return fallbackTitle
        }
        guard normalized.unicodeScalars.count > maxLength else {
            return normalized
        }

        let ellipsis = "..."
        let prefixBudget = max(1, maxLength - ellipsis.unicodeScalars.count)
        var prefix = ""
        var scalarCount = 0
        for character in normalized {
            let charScalars = character.unicodeScalars.count
            if scalarCount + charScalars > prefixBudget {
                break
            }
            prefix.append(character)
            scalarCount += charScalars
        }

        if let lastSpace = prefix.lastIndex(of: " ") {
            let trimmedAtWord = String(prefix[..<lastSpace]).trimmingCharacters(in: .whitespaces)
            if trimmedAtWord.unicodeScalars.count >= prefixBudget / 2 {
                prefix = trimmedAtWord
            }
        }

        let cleanPrefix = prefix.trimmingCharacters(in: .whitespaces)
        return cleanPrefix.isEmpty ? fallbackTitle : "\(cleanPrefix)\(ellipsis)"
    }

    /// Derives a deterministic non-nil RFC 9562 v5-shaped UUID for adopting v0.4.12 unthreaded book messages.
    public static func deterministicLegacyThreadID(forBookID userBookID: String) -> String {
        let digest = SHA256.hash(data: Data("rr-v1|legacy-ask-thread|\(userBookID)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        let hexChars = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(36)
        for index in 0..<16 {
            if index == 4 || index == 6 || index == 8 || index == 10 {
                out.append(0x2D)
            }
            let byte = bytes[index]
            out.append(hexChars[Int(byte >> 4)])
            out.append(hexChars[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func normalizedWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
