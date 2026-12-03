import Foundation
import ReflectionReadCore

enum BookNotesFilter: String, CaseIterable, Identifiable, Sendable {
    case allTime
    case last7Days
    case last30Days
    case voiceOnly
    case textOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .allTime: "All time"
        case .last7Days: "Last 7 days"
        case .last30Days: "Last 30 days"
        case .voiceOnly: "Voice notes"
        case .textOnly: "Text notes"
        }
    }

    func matches(_ note: LocalNote, now: Date = Date()) -> Bool {
        switch self {
        case .allTime:
            true
        case .last7Days:
            note.createdAt >= now.addingTimeInterval(-7 * 86_400)
        case .last30Days:
            note.createdAt >= now.addingTimeInterval(-30 * 86_400)
        case .voiceOnly:
            note.kind == .voice
        case .textOnly:
            note.kind == .text
        }
    }
}
