import Foundation
import ReflectionReadCore
import Testing

struct KeychainTokenStoreTests {
    @Test
    func savesOverwritesLoadsAndClearsTokens() throws {
        let service = "com.rustatian.reflectionread.tests.\(UUID().uuidString)"
        let store = KeychainTokenStore(service: service, account: "session-tokens")
        defer { try? store.clearTokens() }

        #expect(try store.loadTokens() == nil)

        let first = AuthTokens(
            accessToken: "jwt-access-1",
            refreshToken: "refresh-token-1-0123456789abcdef",
            accessTokenExpiresAt: Date(timeIntervalSince1970: 1_800_000_900)
        )
        try store.saveTokens(first)
        #expect(try store.loadTokens() == first)

        let rotated = AuthTokens(
            accessToken: "jwt-access-2",
            refreshToken: "refresh-token-2-0123456789abcdef",
            accessTokenExpiresAt: Date(timeIntervalSince1970: 1_800_001_800)
        )
        try store.saveTokens(rotated)
        #expect(try store.loadTokens() == rotated)

        try store.clearTokens()
        #expect(try store.loadTokens() == nil)
    }
}
