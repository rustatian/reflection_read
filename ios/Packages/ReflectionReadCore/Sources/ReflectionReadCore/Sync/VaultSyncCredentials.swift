import Foundation

public struct VaultSyncCredentials: Sendable, Equatable {
    public let userID: String
    public let masterKey: Data

    public init(userID: String, masterKey: Data) {
        self.userID = userID
        self.masterKey = masterKey
    }
}
