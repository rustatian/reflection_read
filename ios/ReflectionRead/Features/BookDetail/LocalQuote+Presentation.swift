import Foundation
import ReflectionReadCore
import UIKit

extension LocalQuote {
    var formattedDisplayQuote: String {
        QuoteFormValidator.formatDisplayQuote(text)
    }

    var displayLocation: String? {
        QuoteFormValidator.formatDisplayLocation(location)
    }

    var normalizedPersonalNote: String? {
        QuoteFormValidator.normalizedOptionalField(note)
    }

    var formattedTimestamp: String {
        let datePart = createdAt.formatted(.dateTime.month(.abbreviated).day().year())
        let timePart = createdAt.formatted(.dateTime.hour().minute())
        return "\(datePart) · \(timePart)"
    }

    @MainActor
    func copyToPasteboard() {
        UIPasteboard.general.string = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
