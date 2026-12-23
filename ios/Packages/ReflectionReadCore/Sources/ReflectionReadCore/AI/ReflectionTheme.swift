import Foundation

public struct ReflectionTheme: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let headline: String
    public let explanation: String
    public let sourceNoteIDs: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case headline
        case explanation
        case sourceNoteIDs = "source_note_ids"
    }

    public init(
        id: String,
        title: String,
        headline: String,
        explanation: String = "",
        sourceNoteIDs: [String] = []
    ) {
        self.id = id
        self.title = title
        self.headline = headline
        self.explanation = explanation
        self.sourceNoteIDs = sourceNoteIDs
    }
}
