import Foundation

public struct EncryptedRecordDTO: Sendable, Equatable, Identifiable {
    public var id: String { recordID }
    public let recordID: String
    public let version: UInt64
    public let ciphertext: Data
    public let updatedAt: Date
    public let deletedAt: Date?
    public let syncSeq: Int64

    public init(
        recordID: String,
        version: UInt64,
        ciphertext: Data,
        updatedAt: Date = .distantPast,
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0
    ) {
        self.recordID = recordID
        self.version = version
        self.ciphertext = ciphertext
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
    }
}

public struct PushRecordItemDTO: Sendable, Equatable {
    public let recordID: String
    public let expectedVersion: UInt64
    public let version: UInt64
    public let ciphertext: Data
    public let deleted: Bool

    public init(
        recordID: String,
        expectedVersion: UInt64,
        version: UInt64,
        ciphertext: Data,
        deleted: Bool = false
    ) {
        self.recordID = recordID
        self.expectedVersion = expectedVersion
        self.version = version
        self.ciphertext = ciphertext
        self.deleted = deleted
    }
}

public struct RecordConflictDTO: Sendable, Equatable {
    public let recordID: String
    public let serverRecord: EncryptedRecordDTO

    public init(recordID: String, serverRecord: EncryptedRecordDTO) {
        self.recordID = recordID
        self.serverRecord = serverRecord
    }
}

public struct PushRecordsResultDTO: Sendable, Equatable {
    public let nextCursor: Int64
    public let committed: [EncryptedRecordDTO]
    public let conflicts: [RecordConflictDTO]
    public let serverTime: Date

    public init(
        nextCursor: Int64 = 0,
        committed: [EncryptedRecordDTO] = [],
        conflicts: [RecordConflictDTO] = [],
        serverTime: Date = Date()
    ) {
        self.nextCursor = nextCursor
        self.committed = committed
        self.conflicts = conflicts
        self.serverTime = serverTime
    }
}

public struct PullRecordsPageDTO: Sendable, Equatable {
    public let nextCursor: Int64
    public let hasMore: Bool
    public let serverTime: Date
    public let records: [EncryptedRecordDTO]
    public let profile: ReaderProfile?
    public let entitlement: EntitlementInfo?

    public init(
        nextCursor: Int64 = 0,
        hasMore: Bool = false,
        serverTime: Date = Date(),
        records: [EncryptedRecordDTO] = [],
        profile: ReaderProfile? = nil,
        entitlement: EntitlementInfo? = nil
    ) {
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.serverTime = serverTime
        self.records = records
        self.profile = profile
        self.entitlement = entitlement
    }
}

public struct SignedBlobDownloadURL: Sendable, Equatable {
    public let downloadURL: URL
    public let expiresAt: Date

    public init(downloadURL: URL, expiresAt: Date) {
        self.downloadURL = downloadURL
        self.expiresAt = expiresAt
    }
}
