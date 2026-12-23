import Foundation
import SwiftData

/// Frozen SwiftData schema (6.0.0) preserved for lightweight migration to V7.
public enum ReflectionReadSchemaV6: VersionedSchema {
    public static let versionIdentifier = Schema.Version(6, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            LocalQuote.self,
            LocalAskNoteThread.self,
            LocalAskNoteMessage.self,
            ReflectionReadSchemaV6.LocalReflection.self,
            ReflectionReadSchemaV6.LocalReflectionAction.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
    }

    @Model
    public final class LocalReflection {
        #Unique<LocalReflection>([\.id])
        #Index<LocalReflection>([\.userBookID, \.version], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var version: Int
        public var statusRaw: String
        public var whatStayed: String?
        public var whereStuck: String?
        public var ahaMoments: String?
        public var personalConnections: String?
        public var summaryShort: String?
        public var sourceNotesWatermark: Int64
        public var generatedAt: Date?
        public var stale: Bool
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64
        public var recordVersion: Int64 = 0

        public init(
            id: String,
            userBookID: String,
            version: Int = 1,
            status: ReflectionStatusValue = .queued,
            whatStayed: String? = nil,
            whereStuck: String? = nil,
            ahaMoments: String? = nil,
            personalConnections: String? = nil,
            summaryShort: String? = nil,
            sourceNotesWatermark: Int64 = 0,
            generatedAt: Date? = nil,
            stale: Bool = false,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0,
            recordVersion: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.version = version
            self.statusRaw = status.rawValue
            self.whatStayed = whatStayed
            self.whereStuck = whereStuck
            self.ahaMoments = ahaMoments
            self.personalConnections = personalConnections
            self.summaryShort = summaryShort
            self.sourceNotesWatermark = sourceNotesWatermark
            self.generatedAt = generatedAt
            self.stale = stale
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
            self.recordVersion = recordVersion
        }
    }

    @Model
    public final class LocalReflectionAction {
        #Unique<LocalReflectionAction>([\.id])
        #Index<LocalReflectionAction>([\.userBookID, \.sortOrder], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var reflectionID: String?
        public var text: String
        public var isCompleted: Bool
        public var completedAt: Date?
        public var isUserEdited: Bool
        public var sortOrder: Int
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64
        public var recordVersion: Int64 = 0

        public init(
            id: String,
            userBookID: String,
            reflectionID: String? = nil,
            text: String,
            isCompleted: Bool = false,
            completedAt: Date? = nil,
            isUserEdited: Bool = false,
            sortOrder: Int = 0,
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0,
            recordVersion: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.reflectionID = reflectionID
            self.text = text
            self.isCompleted = isCompleted
            self.completedAt = completedAt
            self.isUserEdited = isUserEdited
            self.sortOrder = sortOrder
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
            self.recordVersion = recordVersion
        }
    }
}
