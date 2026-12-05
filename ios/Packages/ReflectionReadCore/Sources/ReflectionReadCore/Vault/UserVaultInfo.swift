import Foundation

public struct UserVaultInfo: Sendable, Equatable {
    public let vaultVersion: UInt32
    public let kdfID: String
    public let recoverySalt: Data
    public let wrappedMasterKey: Data
    public let recoveryKeyVersion: UInt32
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        vaultVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data,
        recoveryKeyVersion: UInt32,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.vaultVersion = vaultVersion
        self.kdfID = kdfID
        self.recoverySalt = recoverySalt
        self.wrappedMasterKey = wrappedMasterKey
        self.recoveryKeyVersion = recoveryKeyVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
