import Foundation

public struct ExistingReflectionThemeInput: Sendable, Equatable {
    public let id: String
    public let title: String
    public let headline: String
    public let explanation: String
    public let sourceNoteIDs: [String]
    public let affected: Bool

    public init(
        id: String,
        title: String,
        headline: String,
        explanation: String = "",
        sourceNoteIDs: [String] = [],
        affected: Bool
    ) {
        self.id = id
        self.title = title
        self.headline = headline
        self.explanation = explanation
        self.sourceNoteIDs = sourceNoteIDs
        self.affected = affected
    }
}
