import Foundation

public struct AuthTokens: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    public let accessTokenExpiresAt: Date
    // Older Keychain entries have no account ID until the server confirms the session.
    public internal(set) var userID: String?

    public init(
        accessToken: String,
        refreshToken: String,
        accessTokenExpiresAt: Date,
        userID: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.userID = userID
    }

    public func isAccessTokenExpired(at now: Date, leeway: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leeway) >= accessTokenExpiresAt
    }
}
