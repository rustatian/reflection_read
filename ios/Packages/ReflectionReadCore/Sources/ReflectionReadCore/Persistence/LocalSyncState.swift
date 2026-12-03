import Foundation
import SwiftData

@Model
public final class LocalSyncState {
    #Unique<LocalSyncState>([\.singletonKey])

    public var singletonKey: String
    public var cursor: Int64
    public var nextOutboxSequence: Int64
    public var lastSyncedAt: Date?

    public init(
        singletonKey: String = "sync",
        cursor: Int64 = 0,
        nextOutboxSequence: Int64 = 1,
        lastSyncedAt: Date? = nil
    ) {
        self.singletonKey = singletonKey
        self.cursor = cursor
        self.nextOutboxSequence = nextOutboxSequence
        self.lastSyncedAt = lastSyncedAt
    }
}
