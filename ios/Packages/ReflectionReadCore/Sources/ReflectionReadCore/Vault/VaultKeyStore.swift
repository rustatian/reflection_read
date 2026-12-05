import Foundation

public protocol VaultKeyStore: Sendable {
    func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey?
    func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError)
    func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError)
}
