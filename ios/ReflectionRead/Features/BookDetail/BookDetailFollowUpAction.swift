import Foundation

enum BookDetailFollowUpAction: Equatable, Sendable {
    case requestAIConsent
    case upgradeToPro(String?)

    var title: LocalizedStringResource {
        switch self {
        case .requestAIConsent: "Enable Cloud AI"
        case .upgradeToPro: "Upgrade to Pro"
        }
    }
}
