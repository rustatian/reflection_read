public struct SyncReport: Sendable, Equatable {
    public let flushedCount: Int
    public let pulledPages: Int
    public let finalCursor: Int64
    public let pendingOutboxCount: Int
    public let syncedProfile: ReaderProfile?

    public init(
        flushedCount: Int = 0,
        pulledPages: Int = 0,
        finalCursor: Int64 = 0,
        pendingOutboxCount: Int = 0,
        syncedProfile: ReaderProfile? = nil
    ) {
        self.flushedCount = flushedCount
        self.pulledPages = pulledPages
        self.finalCursor = finalCursor
        self.pendingOutboxCount = pendingOutboxCount
        self.syncedProfile = syncedProfile
    }
}
