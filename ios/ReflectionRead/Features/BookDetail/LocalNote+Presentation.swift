import Foundation
import ReflectionReadCore

extension LocalNote {
    var trimmedContent: String {
        content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasContent: Bool {
        !trimmedContent.isEmpty
    }

    var trimmedSummary: String? {
        guard let raw = aiSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }
}
