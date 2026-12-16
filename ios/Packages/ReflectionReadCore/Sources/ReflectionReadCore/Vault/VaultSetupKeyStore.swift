/// Only setup and recovery need access to the device-only recovery code.
public protocol VaultSetupKeyStore: VaultKeyStore {
    func loadRecovery(for userID: String) throws(VaultError) -> VaultRecoveryRecord?
    func saveRecovery(_ record: VaultRecoveryRecord, for userID: String) throws(VaultError)
    func deleteRecovery(for userID: String) throws(VaultError)
}
