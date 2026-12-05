import Foundation

public struct StatelessReflectionResult: Sendable, Equatable {
    public let whatStayed: String
    public let whereStuck: String
    public let ahaMoments: String
    public let personalConnections: String
    public let suggestedActions: [String]
    public let summaryShort: String

    public init(
        whatStayed: String,
        whereStuck: String,
        ahaMoments: String,
        personalConnections: String,
        suggestedActions: [String],
        summaryShort: String
    ) {
        self.whatStayed = whatStayed
        self.whereStuck = whereStuck
        self.ahaMoments = ahaMoments
        self.personalConnections = personalConnections
        self.suggestedActions = suggestedActions
        self.summaryShort = summaryShort
    }
}
