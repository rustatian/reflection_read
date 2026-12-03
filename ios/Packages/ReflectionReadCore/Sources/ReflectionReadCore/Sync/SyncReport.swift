public struct SyncReport: Sendable, Equatable {
    public let flushedCount: Int
    public let pulledPages: Int
    public let finalCursor: Int64
    public let pendingOutboxCount: Int

    public init(
        flushedCount: Int = 0,
        pulledPages: Int = 0,
        finalCursor: Int64 = 0,
        pendingOutboxCount: Int = 0
    ) {
        self.flushedCount = flushedCount
        self.pulledPages = pulledPages
        self.finalCursor = finalCursor
        self.pendingOutboxCount = pendingOutboxCount
    }
}
