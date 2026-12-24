import Foundation

struct BookDetailInlineErrorState: Equatable, Sendable {
    let message: String
    let opensSettings: Bool
    let followUp: BookDetailFollowUpAction?
}
