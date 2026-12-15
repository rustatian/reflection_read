import Foundation

/// A device-only recovery code and the exact envelope it unlocks.
public struct VaultRecoveryRecord: Codable, Equatable, Sendable {
    private let rawCode: Data
    public let recoverySalt: Data
    public let wrappedMasterKey: Data
    public let version: UInt32
    public var isPending: Bool

    public init(masterKey: Data, userID: String, version: UInt32, isPending: Bool) throws(VaultError) {
        let code = RecoveryKey.generate()
        let wrapped = try VaultCrypto.wrapMasterKey(masterKey, with: code, userID: userID)
        self.rawCode = code.rawData
        self.recoverySalt = wrapped.recoverySalt
        self.wrappedMasterKey = wrapped.wrappedMasterKey
        self.version = version
        self.isPending = isPending
    }

    public func code() throws(VaultError) -> RecoveryKey {
        try RecoveryKey(rawData: rawCode)
    }

    public func matches(_ vault: UserVaultInfo) -> Bool {
        vault.vaultVersion == VaultCrypto.currentVaultVersion && vault.kdfID == VaultCrypto.kdfIDHKDFSHA256V1
            && vault.recoveryKeyVersion == version && vault.recoverySalt == recoverySalt
            && vault.wrappedMasterKey == wrappedMasterKey
    }

    public func masterKey(for userID: String) throws(VaultError) -> Data {
        try VaultCrypto.unwrapMasterKey(wrappedMasterKey, with: code(), userID: userID, recoverySalt: recoverySalt)
    }
}
