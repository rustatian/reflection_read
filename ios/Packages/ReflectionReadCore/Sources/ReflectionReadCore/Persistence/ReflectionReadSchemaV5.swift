import Foundation
import SwiftData

/// Frozen SwiftData schema (5.0.0) preserved for lightweight migration to V6.
public enum ReflectionReadSchemaV5: VersionedSchema {
    public static let versionIdentifier = Schema.Version(5, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            LocalQuote.self,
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
    public final class LocalAskNoteMessage {
        #Unique<LocalAskNoteMessage>([\.id])
        #Index<LocalAskNoteMessage>([\.userBookID, \.createdAt], [\.deletedAt])

        public var id: String
        public var userBookID: String
        public var roleRaw: String
        public var text: String
        public var directQuotesData: Data
        public var relatedNoteIDs: [String]
        public var insufficientNotes: Bool
        public var createdAt: Date
        public var updatedAt: Date
        public var deletedAt: Date?
        public var syncSeq: Int64
        public var recordVersion: Int64 = 0

        public init(
            id: String,
            userBookID: String,
            role: ChatRoleValue,
            text: String,
            directQuotes: [AskBookNotesQuote] = [],
            relatedNoteIDs: [String] = [],
            insufficientNotes: Bool = false,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            deletedAt: Date? = nil,
            syncSeq: Int64 = 0,
            recordVersion: Int64 = 0
        ) {
            self.id = id
            self.userBookID = userBookID
            self.roleRaw = role.rawValue
            self.text = text
            self.directQuotesData = Self.encodeDirectQuotes(directQuotes)
            self.relatedNoteIDs = relatedNoteIDs
            self.insufficientNotes = insufficientNotes
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncSeq = syncSeq
            self.recordVersion = recordVersion
        }

        private static func encodeDirectQuotes(_ quotes: [AskBookNotesQuote]) -> Data {
            guard !quotes.isEmpty else { return Data() }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? encoder.encode(quotes)) ?? Data()
        }
    }
}
