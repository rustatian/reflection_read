import Foundation

public struct AuthTokens: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    public let accessTokenExpiresAt: Date

    public init(
        accessToken: String,
        refreshToken: String,
        accessTokenExpiresAt: Date
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
    }

    public func isAccessTokenExpired(at now: Date, leeway: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leeway) >= accessTokenExpiresAt
    }
}
