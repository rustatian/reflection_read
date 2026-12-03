import Foundation
import SwiftData

@Model
public final class LocalOutboxEntry {
    #Unique<LocalOutboxEntry>([\.id])
    #Index<LocalOutboxEntry>([\.statusRaw, \.sequenceOrder], [\.entityTypeRaw, \.entityID])

    public var id: String
    public var sequenceOrder: Int64
    public var idempotencyKey: String
    public var entityTypeRaw: String
    public var entityID: String
    public var operationData: Data
    public var statusRaw: String
    public var attemptCount: Int
    public var lastError: String?
    public var nextRetryAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        sequenceOrder: Int64,
        idempotencyKey: String,
        entityType: OutboxEntityType,
        entityID: String,
        operationData: Data,
        status: OutboxStatus = .pending,
        attemptCount: Int = 0,
        lastError: String? = nil,
        nextRetryAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.sequenceOrder = sequenceOrder
        self.idempotencyKey = idempotencyKey
        self.entityTypeRaw = entityType.rawValue
        self.entityID = entityID
        self.operationData = operationData
        self.statusRaw = status.rawValue
        self.attemptCount = attemptCount
        self.lastError = lastError
        self.nextRetryAt = nextRetryAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var status: OutboxStatus {
        get { OutboxStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    public var entityType: OutboxEntityType {
        get { OutboxEntityType(rawValue: entityTypeRaw) ?? .book }
        set { entityTypeRaw = newValue.rawValue }
    }
}
