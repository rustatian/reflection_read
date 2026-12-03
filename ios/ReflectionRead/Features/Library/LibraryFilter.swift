import Foundation
import ReflectionReadCore

enum LibraryFilter: String, CaseIterable, Identifiable, Sendable {
    case reading
    case read
    case all

    var id: String { rawValue }

    func title(count: Int) -> String {
        switch self {
        case .reading: "Reading (\(count))"
        case .read: "Read (\(count))"
        case .all: "All (\(count))"
        }
    }

    func matches(_ status: ReadingStatusValue) -> Bool {
        switch self {
        case .reading: status == .reading
        case .read: status == .read
        case .all: true
        }
    }
}
