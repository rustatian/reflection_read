import Foundation

public struct VaultStoredKey: Sendable, Equatable {
    public let masterKeyData: Data
    public let isSyncedToICloud: Bool

    public init(masterKeyData: Data, isSyncedToICloud: Bool) {
        self.masterKeyData = masterKeyData
        self.isSyncedToICloud = isSyncedToICloud
    }
}
