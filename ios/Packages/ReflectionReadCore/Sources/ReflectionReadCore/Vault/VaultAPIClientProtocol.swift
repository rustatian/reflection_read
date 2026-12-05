import Foundation

public protocol VaultAPIClientProtocol: Sendable {
    func getVault() async throws(APIError) -> UserVaultInfo
    func createVault(
        vaultVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo
    func rotateRecoveryKey(
        expectedRecoveryKeyVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo
}
