import Foundation
import Security

public struct KeychainTokenStore: TokenStore {
    public let service: String
    public let account: String

    public init(
        service: String = "com.rustatian.reflectionread.auth",
        account: String = "session-tokens"
    ) {
        self.service = service
        self.account = account
    }

    public func loadTokens() throws(AuthError) -> AuthTokens? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw .keychainFailure(status)
        }

        do {
            return try JSONDecoder().decode(AuthTokens.self, from: data)
        } catch {
            throw .keychainFailure(errSecDecode)
        }
    }

    public func saveTokens(_ tokens: AuthTokens) throws(AuthError) {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(tokens)
        } catch {
            throw .keychainFailure(errSecParam)
        }

        let updateAttributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery() as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw .keychainFailure(updateStatus)
        }

        var addQuery = baseQuery()
        addQuery[kSecValueData as String] = encoded
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw .keychainFailure(addStatus)
        }
    }

    public func clearTokens() throws(AuthError) {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw .keychainFailure(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
