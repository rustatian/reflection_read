import ReflectionReadCore
import Synchronization

final class InMemoryTokenStore: TokenStore {
    private let storage: Mutex<AuthTokens?>

    init(initialTokens: AuthTokens? = nil) {
        self.storage = Mutex(initialTokens)
    }

    func loadTokens() throws(AuthError) -> AuthTokens? {
        storage.withLock { $0 }
    }

    func saveTokens(_ tokens: AuthTokens) throws(AuthError) {
        storage.withLock { $0 = tokens }
    }

    func clearTokens() throws(AuthError) {
        storage.withLock { $0 = nil }
    }
}
