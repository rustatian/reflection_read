import Foundation

public struct QuotaInfo: Sendable, Equatable {
    public let voiceMinutesUsed: Double
    public let voiceMinutesLimit: Int
    public let reflectionsUsed: Int
    public let reflectionsLimit: Int
    public let insightsUsed: Int
    public let insightsLimit: Int
    public let periodResetsAt: Date

    public init(
        voiceMinutesUsed: Double = 0,
        voiceMinutesLimit: Int = 5,
        reflectionsUsed: Int = 0,
        reflectionsLimit: Int = 2,
        insightsUsed: Int = 0,
        insightsLimit: Int = 2,
        periodResetsAt: Date = .distantFuture
    ) {
        self.voiceMinutesUsed = voiceMinutesUsed
        self.voiceMinutesLimit = voiceMinutesLimit
        self.reflectionsUsed = reflectionsUsed
        self.reflectionsLimit = reflectionsLimit
        self.insightsUsed = insightsUsed
        self.insightsLimit = insightsLimit
        self.periodResetsAt = periodResetsAt
    }
}
