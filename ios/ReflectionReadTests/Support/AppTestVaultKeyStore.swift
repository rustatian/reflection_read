import Foundation
import ReflectionReadCore

struct AppTestVaultKeyStore: VaultKeyStore {
    let userID: String
    let masterKey: Data

    func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey? {
        guard userID.lowercased() == self.userID.lowercased() else { return nil }
        return VaultStoredKey(masterKeyData: masterKey, isSyncedToICloud: false)
    }

    func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError) {}
    func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError) {}
}
