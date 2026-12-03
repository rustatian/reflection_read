import Foundation

enum BookDetailTab: String, CaseIterable, Identifiable, Sendable {
    case notes
    case reflection

    var id: String { rawValue }
}
