import SwiftUI

enum LibraryFilter: String, CaseIterable, Identifiable, Sendable {
    case reading
    case read
    case all

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .reading: "Reading (0)"
        case .read: "Read (0)"
        case .all: "All (0)"
        }
    }
}
